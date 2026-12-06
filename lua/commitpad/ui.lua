---@type CommitPadConfig
local Config = require("commitpad.config")
---@type CommitPadUtils
local Utils = require("commitpad.utils")
---@type CommitPadBuf
local Buf = require("commitpad.buf")
---@type CommitPadGit
local Git = require("commitpad.git")
---@type CommitPadFS
local FS = require("commitpad.fs")
---@type CommitPadStatusPaneModule
local StatusPane = require("commitpad.status_pane")
---@type CommitPadHints
local Hints = require("commitpad.hints")

---@class CommitPadInstance
---@field layout NuiLayout
---@field title_popup NuiPopup
---@field desc_popup NuiPopup
---@field footer_popup? NuiPopup
---@field status_popup? NuiPopup
---@field status? CommitPadStatusPane
---@field is_amend boolean
---@field prev_win? integer
---@field save_snapshot? fun()
---@field toggle_focus? fun()
---@field focus_title? fun()
---@field focus_desc? fun()
---@field focus_footer? fun()
---@field backdrop_win integer
---@field backdrop_buf integer
---@field augroup? integer

---@class CommitPadUI
---@field open fun(opts?: CommitPadOpenOpts)
---@field amend fun()
local M = {}

---@class CommitPadOpenOpts
---@field amend? boolean Whether to open in amend mode

---@type CommitPadInstance|nil
M.instance = nil

-- Responsive popup sizing constants (snacks-style clamping on narrow screens).
-- 86 outer cols = 84 inner cols: fits a 72-char conventional title + " [72/72]" counter with breathing room.
local MIN_INPUT_WIDTH = 86
local MIN_STATUS_WIDTH = 24
local SIDE_BY_SIDE_MIN_WIDTH = MIN_INPUT_WIDTH + MIN_STATUS_WIDTH
local PREFERRED_SIDE_BY_SIDE_WIDTH = 116

-- Conventional Commit Structure: <type>[optional scope][optional !]: <description>
local cc_regex =
    vim.regex([[^\(feat\|fix\|docs\|style\|refactor\|perf\|test\|build\|ci\|chore\|revert\)\%(([^)]\+)\)\?!\?: .]])

--- Extract content from buffers.
---@param title_buf integer
---@param desc_buf integer
---@param footer_buf? integer
---@return string title
---@return string[] desc
---@return string[] footer
local function get_commit_content(title_buf, desc_buf, footer_buf)
    local title = Utils.trim((Buf.get_lines(title_buf)[1] or ""))
    local desc = Buf.get_lines(desc_buf)
    while #desc > 0 and Utils.trim(desc[#desc]) == "" do
        table.remove(desc, #desc)
    end

    local footer = {}
    if footer_buf then
        footer = Buf.get_lines(footer_buf)
        -- Remove leading/trailing empty lines from footer for cleaner append
        while #footer > 0 and Utils.trim(footer[1]) == "" do
            table.remove(footer, 1)
        end
        while #footer > 0 and Utils.trim(footer[#footer]) == "" do
            table.remove(footer, #footer)
        end
    end

    return title, desc, footer
end

--- Release windows, scratch buffers, and autocmds owned by a CommitPad instance.
---@param inst CommitPadInstance
local function cleanup_instance(inst)
    if inst.status then
        inst.status:destroy()
    end
    if inst.augroup then
        pcall(vim.api.nvim_del_augroup_by_id, inst.augroup)
    end
    if inst.backdrop_win and vim.api.nvim_win_is_valid(inst.backdrop_win) then
        pcall(vim.api.nvim_win_close, inst.backdrop_win, true)
    end
    if inst.backdrop_buf and vim.api.nvim_buf_is_valid(inst.backdrop_buf) then
        pcall(vim.api.nvim_buf_delete, inst.backdrop_buf, { force = true })
    end
    if inst.layout then
        pcall(function()
            inst.layout:unmount()
        end)
    end
    if inst.status_popup and inst.status_popup.bufnr and vim.api.nvim_buf_is_valid(inst.status_popup.bufnr) then
        pcall(vim.api.nvim_buf_delete, inst.status_popup.bufnr, { force = true })
    end
end

--- Strip a trailing footer block from HEAD body lines if it matches the active persistent footer.
---@param body_lines string[]
---@param footer_lines string[]
---@return string[]
local function strip_matching_footer(body_lines, footer_lines)
    if #footer_lines == 0 or #body_lines < #footer_lines then
        return body_lines
    end

    local end_idx = #body_lines
    while end_idx > 0 and Utils.trim(body_lines[end_idx]) == "" do
        end_idx = end_idx - 1
    end
    if end_idx < #footer_lines then
        return body_lines
    end

    local start_idx = end_idx - #footer_lines + 1
    for i = 1, #footer_lines do
        if Utils.trim(body_lines[start_idx + i - 1]) ~= Utils.trim(footer_lines[i]) then
            return body_lines
        end
    end

    -- Only strip if the footer is either the whole body or separated by a blank line.
    if start_idx > 1 and Utils.trim(body_lines[start_idx - 1]) ~= "" then
        return body_lines
    end

    local cutoff = start_idx - 1
    while cutoff > 0 and Utils.trim(body_lines[cutoff]) == "" do
        cutoff = cutoff - 1
    end
    local trimmed = {}
    for i = 1, cutoff do
        trimmed[i] = body_lines[i]
    end
    return trimmed
end

-- Check if blink.cmp already wrapped a buffer-local mapping so we don't clobber it on reopen.
---@param buf integer
---@param mode string
---@param lhs string
---@return boolean
local function is_blink_wrapped(buf, mode, lhs)
    local target = vim.api.nvim_replace_termcodes(lhs, true, true, true)
    for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
        if km.desc and vim.startswith(km.desc, "blink.cmp: ") then
            local km_lhs = vim.api.nvim_replace_termcodes(km.lhs, true, true, true)
            if km_lhs == target then
                return true
            end
        end
    end
    return false
end

-- Prioritize active completion menus/ghost text (built-in pum, blink.cmp, nvim-cmp, LuaSnip)
-- over CommitPad's insert-mode pane-jumping keys.
---@param key string
---@return string|nil expr Replacement keycodes if completion consumed the key, or nil to proceed with navigation.
local function handle_active_completion(key)
    if vim.fn.pumvisible() == 1 then
        return key
    end

    local blink = package.loaded["blink.cmp"]
    if blink and blink.is_visible and blink.is_visible() then
        if key == "<CR>" or key == "<Tab>" then
            if blink.select_and_accept and blink.select_and_accept() then
                return ""
            end
        elseif key == "<Down>" or key == "<C-j>" then
            if blink.select_next and blink.select_next() then
                return ""
            end
        elseif key == "<C-k>" then
            if blink.select_prev and blink.select_prev() then
                return ""
            end
        end
    end

    local cmp = package.loaded["cmp"]
    if cmp and cmp.visible and cmp.visible() then
        if key == "<CR>" or key == "<Tab>" then
            if cmp.confirm then
                vim.schedule(function()
                    cmp.confirm({ select = true })
                end)
                return ""
            end
        elseif key == "<Down>" or key == "<C-j>" then
            if cmp.select_next_item then
                vim.schedule(function()
                    cmp.select_next_item()
                end)
                return ""
            end
        elseif key == "<C-k>" then
            if cmp.select_prev_item then
                vim.schedule(function()
                    cmp.select_prev_item()
                end)
                return ""
            end
        end
    end

    if key == "<Tab>" then
        local ls = package.loaded["luasnip"]
        if ls and ls.expand_or_jumpable and ls.expand_or_jumpable() then
            vim.schedule(function()
                ls.expand_or_jump()
            end)
            return ""
        end
    end

    return nil
end

--- Open CommitPad in amend mode.
function M.amend()
    M.open({ amend = true })
end

--- Open the CommitPad UI.
---@param opts? CommitPadOpenOpts
function M.open(opts)
    opts = opts or {}
    local is_amend = opts.amend or false
    local preserved_prev_win = nil

    -- Check validity of the window.
    -- If the user closed the window manually (e.g. :q), M.instance is stale.
    if M.instance then
        if
            M.instance.title_popup
            and M.instance.title_popup.winid
            and vim.api.nvim_win_is_valid(M.instance.title_popup.winid)
        then
            if M.instance.is_amend == is_amend then
                vim.api.nvim_set_current_win(M.instance.title_popup.winid)
                return
            end
            -- Switching between normal and amend modes while open: save draft and preserve origin window.
            if M.instance.save_snapshot then
                M.instance.save_snapshot()
            end
            if M.instance.prev_win and vim.api.nvim_win_is_valid(M.instance.prev_win) then
                preserved_prev_win = M.instance.prev_win
            end
        end
        -- State was stale or mode is switching, clean up before reopening
        cleanup_instance(M.instance)
        M.instance = nil
    end

    local Popup = require("nui.popup")
    local Layout = require("nui.layout")

    -- Remember where user was, so closing returns there
    local prev_win = preserved_prev_win or vim.api.nvim_get_current_win()

    local body_path, title_path, footer_path, root = FS.draft_paths_for_worktree(is_amend)
    if not body_path or not title_path or not footer_path or not root then
        Utils.notify("Not inside a git worktree.", vim.log.levels.ERROR)
        return
    end

    local title_buf = Buf.load_file(title_path, "gitcommit")
    -- Without this, Neovim forces a gitcommit newline at char 73, which breaks the single-line layout.
    vim.bo[title_buf].textwidth = 0

    local desc_buf = Buf.load_file(body_path, "markdown")
    local body_tw = Config.options.body_textwidth or 0
    vim.bo[desc_buf].textwidth = body_tw
    if body_tw > 0 then
        -- Ensure auto-wrapping (`t`) is active and existing long lines aren't broken (`l`)
        -- while keeping ftplugin formatoptions (e.g. markdown list continuation).
        local fo = vim.bo[desc_buf].formatoptions
        if not fo:find("t", 1, true) then
            fo = fo .. "t"
        end
        if not fo:find("l", 1, true) then
            fo = fo .. "l"
        end
        vim.bo[desc_buf].formatoptions = fo
    end

    -- Footer buffer is only loaded if enabled
    local footer_buf = nil
    if Config.options.footer then
        footer_buf = Buf.load_file(footer_path, "markdown")
        -- Trailers (e.g. Signed-off-by, URLs) should never auto-wrap across lines.
        vim.bo[footer_buf].textwidth = 0
    end

    ---@return boolean loaded
    local function load_head_to_buffers()
        local out, _ = Git.out({ "git", "log", "-1", "--pretty=%B" }, root)
        if not out then
            return false
        end

        local lines = vim.split(out, "\n")
        local title = table.remove(lines, 1) or ""
        while #lines > 0 and Utils.trim(lines[1]) == "" do
            table.remove(lines, 1)
        end
        if footer_buf then
            local _, _, footer_lines = get_commit_content(title_buf, desc_buf, footer_buf)
            lines = strip_matching_footer(lines, footer_lines)
        end
        Buf.set_lines(title_buf, { title })
        Buf.set_lines(desc_buf, lines)
        return true
    end

    -- If amend buffers are effectively empty (whitespace only), pull HEAD
    if is_amend then
        local t_lines = Buf.get_lines(title_buf)
        local d_lines = Buf.get_lines(desc_buf)

        -- Checks if buffer content is effectively empty
        local function is_buf_empty(lines)
            return Utils.trim(table.concat(lines, "")) == ""
        end

        if is_buf_empty(t_lines) and is_buf_empty(d_lines) then
            load_head_to_buffers()
            Buf.save(title_buf)
            Buf.save(desc_buf)
        end
    end

    local show_title_hints = Config.options.hints.titles ~= false
    local border_top = " Title"
    if is_amend and show_title_hints then
        border_top = " Title [Amend] "
    end

    local title_popup = Popup({
        border = { style = "rounded", text = { top = border_top, top_align = "left" } },
        enter = true,
        focusable = true,
        bufnr = title_buf,
    })

    local desc_popup = Popup({
        border = { style = "rounded", text = { top = " Body", top_align = "left" } },
        enter = false,
        focusable = true,
        bufnr = desc_buf,
    })

    local footer_popup = nil
    if Config.options.footer and footer_buf then
        local footer_border_top = show_title_hints and " Footer (Persistent)" or " Footer"
        footer_popup = Popup({
            border = { style = "rounded", text = { top = footer_border_top, top_align = "left" } },
            enter = false,
            focusable = true,
            bufnr = footer_buf,
        })
    end

    local status_popup = nil
    if Config.options.stage_files then
        local status_buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(status_buf, 0, -1, false, { " Loading status..." })
        vim.bo[status_buf].filetype = "text"
        vim.bo[status_buf].modifiable = false

        status_popup = Popup({
            border = { style = "rounded", text = { top = " Status ", top_align = "left" } },
            enter = false,
            focusable = true, -- Must be focusable for scrolling/navigation
            bufnr = status_buf,
            win_options = {
                winhighlight = "Normal:Comment,FloatBorder:Comment,FloatTitle:Comment",
                wrap = false, -- Enable horizontal scroll by disabling wrap
            },
        })
    end

    local status = StatusPane.new(status_popup)

    local origin_tab = vim.api.nvim_win_get_tabpage(prev_win)

    local function compute_layout()
        local editor_width = vim.o.columns
        local editor_height = vim.o.lines

        -- Wide screens use 70% width; narrow screens reduce side padding down to 2 cols/side
        -- so the main input box keeps room for a full 72-char conventional title + counter.
        local total_margin = math.min(4, math.floor(editor_width * 0.12))
        local max_width = math.max(1, editor_width - total_margin)
        local stacked = status_popup ~= nil and max_width < SIDE_BY_SIDE_MIN_WIDTH
        local preferred_width = (status_popup ~= nil and not stacked) and PREFERRED_SIDE_BY_SIDE_WIDTH or MIN_INPUT_WIDTH
        local target_width = math.max(preferred_width, math.floor(editor_width * 0.70 + 0.5))
        local width = math.min(editor_width, math.max(3, math.min(max_width, target_width)))

        local status_width = nil
        if status_popup and not stacked then
            status_width = math.max(MIN_STATUS_WIDTH, math.min(math.floor(width * 0.30), width - MIN_INPUT_WIDTH))
        end

        local top = (vim.o.showtabline == 2 or (vim.o.showtabline == 1 and #vim.api.nvim_list_tabpages() > 1)) and 1 or 0
        local bottom = vim.o.cmdheight + (vim.o.laststatus >= 2 and 1 or 0)
        local available_height = math.max(1, editor_height - top - bottom)
        local height = math.min(available_height, math.max(14, math.floor(editor_height * 0.65)))

        return {
            editor_width = editor_width,
            editor_height = editor_height,
            stacked = stacked,
            status_width = status_width,
            geometry = {
                relative = "editor",
                position = "50%",
                size = {
                    width = width,
                    height = height,
                },
            },
        }
    end

    local layout_state = compute_layout()

    -- Setup namespaces
    local ns_id = vim.api.nvim_create_namespace("commitpad_counter")
    local lint_ns = vim.api.nvim_create_namespace("commitpad_lint")

    -- Combined logic: Enforce single-line title + Update Char Counter + Lint
    -- Triggers on every change to keep UI in sync
    local function update_title()
        if not vim.api.nvim_buf_is_valid(title_buf) then
            return
        end

        local lines = vim.api.nvim_buf_get_lines(title_buf, 0, -1, false)

        -- 1. Enforce single line
        if #lines > 1 then
            local joined = table.concat(lines, " ")
            Buf.set_lines(title_buf, { joined })
            -- If in insert mode, put cursor at end of line to avoid jumping to start
            if vim.api.nvim_get_mode().mode == "i" then
                vim.api.nvim_win_set_cursor(0, { 1, #joined })
            end
            -- Update local var so counter uses the corrected text
            lines = { joined }
        end

        local line = lines[1] or ""

        -- 2. Char Counter logic
        local count = vim.fn.strchars(line)
        local limit_soft = 50
        local limit_hard = 72

        local hl = "Comment" -- Default
        if count > limit_hard then
            hl = "ErrorMsg" -- Red
        elseif count > limit_soft then
            hl = "WarningMsg" -- Yellow
        end

        vim.api.nvim_buf_clear_namespace(title_buf, ns_id, 0, -1)
        vim.api.nvim_buf_set_extmark(title_buf, ns_id, 0, 0, {
            virt_text = { { string.format(" [%d/%d]", count, limit_hard), hl } },
            virt_text_pos = "right_align",
            hl_mode = "combine",
        })

        -- 3. Conventional Commit Lint
        vim.api.nvim_buf_clear_namespace(title_buf, lint_ns, 0, -1)
        if #line > 0 then
            local is_valid = cc_regex:match_str(line)

            if not is_valid then
                -- Check if the first word is a valid type
                local first_word = line:match("^(%w+)")
                local valid_types = {
                    feat = 1,
                    fix = 1,
                    chore = 1,
                    docs = 1,
                    refactor = 1,
                    style = 1,
                    test = 1,
                    perf = 1,
                    ci = 1,
                    build = 1,
                    revert = 1,
                }

                local end_col = #line
                if first_word and not valid_types[first_word] then
                    end_col = #first_word
                end

                vim.api.nvim_buf_set_extmark(title_buf, lint_ns, 0, 0, {
                    end_col = end_col,
                    hl_group = "DiagnosticUnderlineWarn",
                })
            end
        end
    end

    local close_augroup = vim.api.nvim_create_augroup("commitpad_autoclose", { clear = true })
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
        group = close_augroup,
        buffer = title_buf,
        callback = update_title,
    })

    -- Construct layout boxes dynamically based on config and available width
    local function build_main_box(stacked, status_width)
        local layout_boxes = {
            Layout.Box(title_popup, { size = 3 }),
            Layout.Box(desc_popup, { grow = 1 }),
        }
        if Config.options.footer and footer_popup then
            table.insert(layout_boxes, Layout.Box(footer_popup, { size = "20%" }))
        end

        if not status_popup then
            return Layout.Box(layout_boxes, { dir = "col" })
        end

        if stacked then
            return Layout.Box({
                Layout.Box(layout_boxes, { dir = "col", grow = 1 }),
                Layout.Box(status_popup, { size = "30%" }),
            }, { dir = "col" })
        end

        return Layout.Box({
            Layout.Box(layout_boxes, { dir = "col", grow = 1 }),
            Layout.Box(status_popup, { size = status_width or "30%" }),
        }, { dir = "row" })
    end

    local layout = Layout(layout_state.geometry, build_main_box(layout_state.stacked, layout_state.status_width))

    -- Define a pure black highlight for the backdrop
    vim.api.nvim_set_hl(0, "CommitPadBackdrop", { bg = "#000000", default = true })

    -- Create Backdrop
    local backdrop_buf = vim.api.nvim_create_buf(false, true)
    local backdrop_win = vim.api.nvim_open_win(backdrop_buf, false, {
        relative = "editor",
        width = vim.o.columns,
        height = vim.o.lines,
        row = 0,
        col = 0,
        style = "minimal",
        focusable = false,
        zindex = 40,                                                    -- Lower than Nui (default 50)
    })
    vim.api.nvim_set_option_value("winblend", 40, { win = backdrop_win }) -- Darker backdrop (0=opaque, 100=trans)
    vim.api.nvim_set_option_value("winhighlight", "Normal:CommitPadBackdrop", { win = backdrop_win })
    vim.bo[backdrop_buf].buftype = "nofile"
    vim.bo[backdrop_buf].filetype = "commitpad_backdrop"

    local function save_snapshot()
        -- Simply trigger a save on the buffers. Neovim handles the file write and undo sync.
        -- Using 'write' instead of 'update' ensures disk state is synced even if modified flag is stale.
        Buf.save(title_buf)
        Buf.save(desc_buf)
        if footer_buf then
            Buf.save(footer_buf)
        end
    end

    local instance = {
        layout = layout,
        title_popup = title_popup,
        desc_popup = desc_popup,
        footer_popup = footer_popup,
        status_popup = status_popup,
        status = status,
        is_amend = is_amend,
        prev_win = prev_win,
        save_snapshot = save_snapshot,
        backdrop_win = backdrop_win,
        backdrop_buf = backdrop_buf,
        augroup = close_augroup,
    }
    M.instance = instance

    local function restore_prev_window()
        if prev_win and vim.api.nvim_win_is_valid(prev_win) then
            pcall(vim.api.nvim_set_current_win, prev_win)
        end
    end

    -- Logic for closing the layout and optionally restoring focus
    local function close(skip_restore)
        if M.instance then
            cleanup_instance(M.instance)
            M.instance = nil
        end
        -- Only jump back to original window if we are NOT skipping it.
        -- (skip_restore is true when we are closing because focus moved to another popup)
        if not skip_restore then
            restore_prev_window()
        end
    end

    local function close_with_save(skip_restore)
        save_snapshot()
        close(skip_restore)
    end

    local function focus_popup(popup)
        if popup and popup.winid and vim.api.nvim_win_is_valid(popup.winid) then
            vim.api.nvim_set_current_win(popup.winid)
        end
    end

    -- stylua: ignore start
    local function focus_title() focus_popup(title_popup) end
    local function focus_desc() focus_popup(desc_popup) end
    local function focus_footer() focus_popup(footer_popup) end
    local function focus_status() focus_popup(status_popup) end
    -- stylua: ignore end

    -- Precalculate cycle to avoid table allocation on every keypress (Upvalue)
    -- NOTE: order matters
    local focus_cycle = { title_popup, desc_popup }
    if footer_popup then
        table.insert(focus_cycle, footer_popup)
    end
    if status_popup then
        table.insert(focus_cycle, status_popup)
    end

    local function toggle_focus()
        -- ensure we end up in Normal mode even if Tab is pressed from Insert
        vim.cmd("stopinsert")

        local cur = vim.api.nvim_get_current_win()

        for i, popup in ipairs(focus_cycle) do
            if popup.winid == cur then
                local next_idx = (i % #focus_cycle) + 1
                focus_popup(focus_cycle[next_idx])
                return
            end
        end

        -- Fallback: If focus is lost or outside the cycle (e.g., backdrop), reset to title
        focus_title()
    end

    instance.toggle_focus = toggle_focus
    instance.focus_title = focus_title
    instance.focus_desc = focus_desc
    instance.focus_footer = focus_footer

    -- Helpers for cross-pane navigation
    local last_input_win = nil

    local function jump_to_status()
        vim.cmd("stopinsert")
        last_input_win = vim.api.nvim_get_current_win()
        focus_status()
        status:render_hover()
    end

    local function jump_from_status()
        status:clear_hover()
        if last_input_win and vim.api.nvim_win_is_valid(last_input_win) then
            vim.api.nvim_set_current_win(last_input_win)
        else
            focus_title()
        end
    end

    local function clear_all()
        Buf.set_lines(title_buf, { "" })
        Buf.set_lines(desc_buf, { "" })
        update_title()
        -- Explicitly NOT clearing footer_buf
        Utils.notify("Cleared Title and Body.")
    end

    local function do_reset_amend()
        if load_head_to_buffers() then
            update_title()
            Utils.notify("Reset to HEAD.")
        else
            Utils.notify("Failed to load HEAD commit message.", vim.log.levels.WARN)
        end
    end

    local function do_commit(push_after)
        -- 1) Collect and validate message parts from current buffers.
        local title, desc, footer = get_commit_content(title_buf, desc_buf, footer_buf)
        if title == "" then
            Utils.notify("Title is empty (first -m).", vim.log.levels.WARN)
            return
        end

        -- 2) Execute git commit/amend synchronously; stop early on failure.
        local short_hash, res = Git.commit_message(root, title, desc, footer, is_amend)
        if res and res.code == 0 then
            if short_hash then
                Utils.notify(string.format("Committed `%s`: %s", short_hash, title))
            else
                Utils.notify(string.format("Committed: %s", title))
            end

            if push_after then
                -- 3) Optional async push step; commit stays successful even if push fails.
                local full_hash, branch = Git.resolve_push_target(root)
                if full_hash and branch then
                    local shown_hash = short_hash or full_hash:sub(1, 7)
                    Utils.notify(string.format("Pushing `%s` to `%s`...", shown_hash, branch))

                    Git.push_head_async(root, {
                        branch = branch,
                        full_hash = full_hash,
                        force_with_lease = is_amend,
                    }, function(push_res)
                        vim.schedule(function()
                            if push_res and push_res.code == 0 then
                                Utils.notify(string.format("Pushed `%s` to `%s`.", shown_hash, branch))
                            else
                                local err = (push_res and Utils.trim(push_res.stderr or "")) or ""
                                if err == "" then
                                    err = (push_res and Utils.trim(push_res.stdout or "")) or ""
                                end
                                -- stylua: ignore
                                Utils.notify(
                                    string.format("Push failed for `%s`: %s", shown_hash,
                                        err ~= "" and err or "Push failed."),
                                    vim.log.levels.ERROR
                                )
                            end
                        end)
                    end)
                else
                    Utils.notify("Committed, but failed to resolve hash/branch for push.", vim.log.levels.ERROR)
                end
            end

            -- 4) Commit succeeded: clear input drafts, keep footer, then close UI.
            Buf.set_lines(title_buf, { "" })
            Buf.set_lines(desc_buf, { "" })
            save_snapshot()

            if not is_amend then
                FS.clear_amend_drafts(root)
            end

            close()
        else
            -- Commit failed: keep draft buffers intact for retry/edit.
            local err = (res and Utils.trim(res.stderr or "")) or ""
            if err == "" then
                err = (res and Utils.trim(res.stdout or "")) or ""
            end
            Utils.notify(err ~= "" and err or "Commit failed.", vim.log.levels.ERROR)
            -- keep draft intact on failure
        end
    end

    -- Autosave on exit while CommitPad is open
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = close_augroup,
        callback = save_snapshot,
    })

    layout:mount()

    -- PERF: Defer status calculation to non-blocking callback to allow instant window mounting.
    if Config.options.stage_files and status_popup then
        status:refresh_async(Git, root, layout_state.geometry.size.width)
    end

    -- Auto-close on focus lost
    vim.api.nvim_create_autocmd("WinLeave", {
        group = close_augroup,
        callback = function()
            vim.schedule(function()
                if M.instance ~= instance then
                    return
                end
                local cur = vim.api.nvim_get_current_win()
                local is_internal = (cur == M.instance.title_popup.winid)
                    or (cur == M.instance.desc_popup.winid)
                    or (M.instance.footer_popup and cur == M.instance.footer_popup.winid)
                    or (M.instance.status_popup and cur == M.instance.status_popup.winid)

                if not is_internal then
                    -- Pass true to skip restoring the previous window, preventing the new popup from being buried
                    close_with_save(true)
                end
            end)
        end,
    })
    if status_popup then
        status:setup_autocmds(close_augroup)
    end

    local function apply_win_opts(win, win_opts_raw)
        local win_opts = win_opts_raw or {}
        local spell = win_opts.spell
        if spell == nil then
            -- Inherit from global vim.go.spell by default.
            spell = vim.go.spell
        end
        pcall(vim.api.nvim_set_option_value, "spell", spell, { win = win })
        if win_opts.wrap ~= nil then
            pcall(vim.api.nvim_set_option_value, "wrap", win_opts.wrap, { win = win })
        end
        if win_opts.linebreak ~= nil then
            pcall(vim.api.nvim_set_option_value, "linebreak", win_opts.linebreak, { win = win })
        end
    end

    apply_win_opts(title_popup.winid)
    apply_win_opts(desc_popup.winid)
    if footer_popup then
        apply_win_opts(footer_popup.winid)
    end
    if status_popup then
        -- Keep status rows unwrapped so vertical movement stays row-accurate.
        apply_win_opts(status_popup.winid, { spell = false, wrap = false, linebreak = false })
        status:apply_highlights()
    end

    local is_clean = Utils.trim((Buf.get_lines(title_buf)[1] or "")) == ""
    local mappings = Config.options.mappings
    local map_commit = mappings.commit
    local map_commit_and_push = mappings.commit_and_push
    local map_clear_or_reset = mappings.clear_or_reset
    local map_jump_to_status = mappings.jump_to_status
    local map_jump_to_input = mappings.jump_to_input
    local map_stage_toggle = mappings.stage_toggle

    local function render_control_hints()
        if not Config.options.hints.controls then
            title_popup.border:set_text("bottom", "", "left")
            return
        end
        if not title_popup.winid or not vim.api.nvim_win_is_valid(title_popup.winid) then
            return
        end

        local available = math.max(0, vim.api.nvim_win_get_width(title_popup.winid) - 2)
        local hint = Hints.pick_control_hint({
            is_amend = is_amend,
            map_commit = map_commit,
            map_commit_and_push = map_commit_and_push,
            map_clear_or_reset = map_clear_or_reset,
            available_width = available,
        })
        title_popup.border:set_text("bottom", hint.text, hint.align)
    end

    render_control_hints()
    local resize_pending = false
    local editor_resized = false
    vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
        group = close_augroup,
        callback = function(event)
            if event.event == "VimResized" then
                editor_resized = true
            else
                local resized = vim.v.event.windows or {}
                if not vim.tbl_contains(resized, title_popup.winid) then
                    return
                end
            end
            if resize_pending then
                return
            end
            resize_pending = true
            vim.schedule(function()
                local should_relayout = editor_resized
                resize_pending, editor_resized = false, false
                if M.instance ~= instance or vim.api.nvim_get_current_tabpage() ~= origin_tab then
                    return
                end
                if should_relayout and layout.winid and vim.api.nvim_win_is_valid(layout.winid) then
                    local next_state = compute_layout()
                    if not vim.deep_equal(layout_state, next_state) then
                        local box_changed = layout_state.stacked ~= next_state.stacked
                            or layout_state.status_width ~= next_state.status_width
                        local width_changed = layout_state.geometry.size.width ~= next_state.geometry.size.width
                        layout_state = next_state
                        if box_changed then
                            layout:update(layout_state.geometry,
                                build_main_box(layout_state.stacked, layout_state.status_width))
                        else
                            layout:update(layout_state.geometry)
                        end
                        if status_popup then
                            if width_changed or box_changed then
                                status:rerender(layout_state.geometry.size.width)
                            else
                                status:render_hover()
                            end
                        end
                    end
                    if vim.api.nvim_win_is_valid(backdrop_win) then
                        local backdrop = vim.api.nvim_win_get_config(backdrop_win)
                        if backdrop.width ~= vim.o.columns or backdrop.height ~= vim.o.lines then
                            vim.api.nvim_win_set_config(backdrop_win, { width = vim.o.columns, height = vim.o.lines })
                        end
                    end
                end
                render_control_hints()
            end)
        end,
    })

    local function map(buf, modes, lhs, rhs, desc, map_opts)
        vim.keymap.set(
            modes,
            lhs,
            rhs,
            vim.tbl_extend("force", { buffer = buf, silent = true, nowait = true, desc = desc }, map_opts or {})
        )
    end

    -- stylua: ignore
    local function map_primary_actions(buf, clear_modes, close_desc)
        map(buf, "n", "q", close_with_save, close_desc)
        map(buf, "n", "<Esc>", close_with_save, close_desc)
        if is_amend then
            map(buf, clear_modes, map_clear_or_reset, do_reset_amend, "Reset to HEAD")
        else
            map(buf, clear_modes, map_clear_or_reset, clear_all, "Clear Body/Title")
        end
        map(buf, "n", map_commit, function() do_commit(false) end, "Commit")
        map(buf, "n", map_commit_and_push, function() do_commit(true) end, "Commit and Push")
        map(buf, "n", "<Tab>", toggle_focus, "Toggle focus")
    end

    local input_buffers = { title_buf, desc_buf }
    if footer_buf then
        table.insert(input_buffers, footer_buf)
    end

    for _, buf in ipairs(input_buffers) do
        map_primary_actions(buf, { "n", "i" }, "Close (Auto-Save)")
        -- Prevents jump out of the CommitPad popup
        map(buf, "n", "<C-w><C-l>", close_with_save, "Close (Auto-Save)")
        map(buf, "n", "<C-w><C-h>", close_with_save, "Close (Auto-Save)")

        if status_popup then
            -- Jump to the Status box
            map(buf, "n", map_jump_to_status, jump_to_status, "Jump to Status")
            map(buf, "n", "]]", jump_to_status, "Jump to Status")
        end
    end

    -- stylua: ignore
    if status_popup then
        local buf = status_popup.bufnr
        map_primary_actions(buf, "n", "Close")
        map(buf, "n", map_jump_to_input, jump_from_status, "Jump to Input")
        map(buf, "n", "[[", jump_from_status, "Jump to Input")
        map(buf, "n", map_stage_toggle,
            function() status:toggle_stage_under_cursor(Git, root, layout_state.geometry.size.width) end, "Toggle Stage")
        map(buf, "n", "yy", function() status:yank_line() end, "Yank Full Status Line")
    end

    -- Map an insert-mode navigation key without clobbering blink.cmp wrappers on reopen,
    -- and yielding to active completion menus/hints before jumping panes.
    local function map_insert_nav(buf, lhs, action_fn, desc)
        if is_blink_wrapped(buf, "i", lhs) then
            return
        end
        map(buf, "i", lhs, function()
            local handled = handle_active_completion(lhs)
            if handled ~= nil then
                return handled
            end
            vim.schedule(action_fn)
            return ""
        end, desc, { expr = true })
    end

    -- Specific navigation
    map(title_buf, "n", "<C-j>", focus_desc, "Focus Down")
    map(desc_buf, "n", "<C-k>", focus_title, "Focus Up")
    map_insert_nav(desc_buf, "<C-k>", function()
        if M.instance and M.instance.focus_title then
            M.instance.focus_title()
        end
    end, "Focus Up")

    if Config.options.footer and footer_popup then
        map(desc_buf, "n", "<C-j>", focus_footer, "Focus Down")
        map_insert_nav(desc_buf, "<C-j>", function()
            if M.instance and M.instance.footer_popup and M.instance.focus_footer then
                M.instance.focus_footer()
            end
        end, "Focus Down")
        map(footer_buf, "n", "<C-k>", focus_desc, "Focus Up")
        map_insert_nav(footer_buf, "<C-k>", function()
            if M.instance and M.instance.focus_desc then
                M.instance.focus_desc()
            end
        end, "Focus Up")
    end

    -- QoL j/k navigation (conditional buffer jumping)
    local function smart_j()
        local cur = vim.api.nvim_get_current_buf()
        local line = vim.api.nvim_win_get_cursor(0)[1]
        local count = vim.api.nvim_buf_line_count(cur)
        local step = vim.v.count1

        if cur == title_buf then
            focus_desc()
            vim.cmd("normal! gg")
        elseif cur == desc_buf then
            if line == count then
                if footer_popup then
                    focus_footer()
                else
                    focus_title()
                end
                vim.cmd("normal! gg")
            else
                vim.cmd("normal! " .. step .. "j")
            end
        elseif footer_popup and cur == footer_buf then
            if line == count then
                focus_title()
                vim.cmd("normal! gg")
            else
                vim.cmd("normal! " .. step .. "j")
            end
        end
    end

    local function smart_k()
        local cur = vim.api.nvim_get_current_buf()
        local line = vim.api.nvim_win_get_cursor(0)[1]
        local step = vim.v.count1

        if cur == title_buf then
            if footer_popup then
                focus_footer()
            else
                focus_desc()
            end
            vim.cmd("normal! G")
        elseif cur == desc_buf then
            if line == 1 then
                focus_title()
                -- Title is always 1 line, no need to move cursor
            else
                vim.cmd("normal! " .. step .. "k")
            end
        elseif footer_popup and cur == footer_buf then
            if line == 1 then
                focus_desc()
                vim.cmd("normal! G")
            else
                vim.cmd("normal! " .. step .. "k")
            end
        end
    end

    -- Smart h/l navigation between input buffers and status box
    local function smart_l()
        local step = vim.v.count1
        if not status_popup then
            vim.cmd("normal! " .. step .. "l")
            return
        end

        local line = vim.api.nvim_get_current_line()
        local char_count = vim.fn.strchars(line)
        local cur_char = vim.fn.charcol(".")

        -- If line is empty or cursor is at the last character (UTF-8 aware), jump to status
        if char_count == 0 or cur_char >= char_count then
            jump_to_status()
        else
            vim.cmd("normal! " .. step .. "l")
        end
    end

    local function smart_h()
        local col = vim.api.nvim_win_get_cursor(0)[2]
        -- If cursor is at the first character of the status buffer, jump back
        if col == 0 then
            jump_from_status()
        else
            vim.cmd("normal! " .. vim.v.count1 .. "h")
        end
    end

    local function move_status(delta)
        if not status_popup or vim.api.nvim_get_current_buf() ~= status_popup.bufnr then
            return
        end

        local s_win = status_popup.winid
        if not s_win or not vim.api.nvim_win_is_valid(s_win) then
            return
        end

        local step = math.max(1, vim.v.count1)
        local cursor = vim.api.nvim_win_get_cursor(s_win)
        local row = cursor[1] + (delta * step)
        local total = vim.api.nvim_buf_line_count(status_popup.bufnr)
        row = math.max(1, math.min(total, row))

        local line = vim.api.nvim_buf_get_lines(status_popup.bufnr, row - 1, row, false)[1] or ""
        local col = math.min(cursor[2], #line)
        vim.api.nvim_win_set_cursor(s_win, { row, col })
    end

    -- Apply smart navigation to all buffers
    for _, b in ipairs(input_buffers) do
        map(b, "n", "j", smart_j, "Smart Down")
        map(b, "n", "k", smart_k, "Smart Up")
        map(b, "n", "<Down>", smart_j, "Smart Down")
        map(b, "n", "<Up>", smart_k, "Smart Up")

        if status_popup then
            map(b, "n", "l", smart_l, "Smart Right")
            map(b, "n", "<Right>", smart_l, "Smart Right")
        end
    end

    -- Apply smart_h to status buffer
    if status_popup then
        map(status_popup.bufnr, "n", "<Down>", function()
            move_status(1)
        end, "Move Down")
        map(status_popup.bufnr, "n", "<Up>", function()
            move_status(-1)
        end, "Move Up")
        map(status_popup.bufnr, "n", "h", smart_h, "Smart Left")
        map(status_popup.bufnr, "n", "<Left>", smart_h, "Smart Left")
    end

    -- QoL navigation using the fact that Title is always one-liner.
    local function jump_from_title_insert()
        if M.instance and M.instance.toggle_focus then
            M.instance.toggle_focus()
        end
    end
    map_insert_nav(title_buf, "<CR>", jump_from_title_insert, "Jump to body")
    map_insert_nav(title_buf, "<Tab>", jump_from_title_insert, "Jump to body")
    map_insert_nav(title_buf, "<Down>", jump_from_title_insert, "Jump to body")
    map_insert_nav(title_buf, "<C-j>", jump_from_title_insert, "Jump to body")
    map(title_buf, "n", "o", toggle_focus, "Jump to body")
    map(title_buf, "n", "O", toggle_focus, "Jump to body")

    update_title()

    focus_title()
    if is_clean then
        vim.cmd("startinsert")
    end
end

return M
