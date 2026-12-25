# herdr.el reference

Every command, key, user option, face, hook and Lisp entry point. For how they fit together, read
[GUIDE.md](GUIDE.md).

herdr.el binds no global key. Keys below belong to the dashboard, the menus, or the message
buffers.

## Contents

- [Commands](#commands)
- [Keys](#keys)
- [User options](#user-options)
- [Faces](#faces)
- [Hooks](#hooks)
- [Variables](#variables)
- [Lisp interface](#lisp-interface)
- [Files and buffers](#files-and-buffers)

## Commands

A prefix argument is written `C-u`.

### Attaching

| Command | Does |
| --- | --- |
| `herdr-attach-agent` | attach one of the core's agents |
| `herdr-attach-plain-terminal` | attach one of the core's terminals that runs no agent |
| `herdr-jump` | show any running agent, attaching it when Emacs has no buffer for it |

### The core

| Command | Does |
| --- | --- |
| `herdr-restart-server` | restart the core through `server.restart`; terminals keep running and keep their ids |
| `herdr-update` | run `hc update` in `*herdr-update*`, which swaps the binary and restarts the core, terminals running on |

### The agent at hand

| Command | Does |
| --- | --- |
| `herdr-toggle-agent` | show the current workspace's agent at its prompt, or hide the agent window on the frame; `C-u` reads the agent |
| `herdr-switch-agent` | read one of the workspace's agents and show it at its prompt; `C-u` offers every agent |
| `herdr-next-agent` | make the next agent of the workspace the foreground one; a numeric prefix steps further |
| `herdr-previous-agent` | make the previous agent the foreground one; a numeric prefix steps further |

### Messages and context

`herdr-message-...` commands read a message and send it with the context at point;
`herdr-send-...` commands send the context alone. Commands with `recent` take the agent used most
recently in their scope without asking.

| Command | Agent |
| --- | --- |
| `herdr-message-send` | the foreground agent; `C-u` reads one |
| `herdr-message-send-session` | read from every agent |
| `herdr-message-send-recent-session` | most recent anywhere |
| `herdr-message-send-project-session` | read from the current project |
| `herdr-message-send-recent-project-session` | most recent in the current project |
| `herdr-message-send-workspace-session` | read from the current editor workspace |
| `herdr-message-send-recent-workspace-session` | most recent in the current editor workspace |
| `herdr-message-send-primary-session` | the primary agent; binds one to the project on first use |
| `herdr-send` | the foreground agent; `C-u` reads one |
| `herdr-send-session` | read from every agent |
| `herdr-send-recent-session` | most recent anywhere |
| `herdr-send-project-session` | read from the current project |
| `herdr-send-recent-project-session` | most recent in the current project |
| `herdr-send-workspace-session` | read from the current editor workspace |
| `herdr-send-recent-workspace-session` | most recent in the current editor workspace |
| `herdr-send-primary-session` | the primary agent; binds one to the project on first use |

While a message is being written:

| Command | Does |
| --- | --- |
| `herdr-message-edit-from-minibuffer` | move the draft from the minibuffer to a `*herdr message*` buffer |
| `herdr-message-send-in-place` | send without moving the cursor to the agent |
| `herdr-message-commit` | send the `*herdr message*` buffer |
| `herdr-message-cancel` | discard the `*herdr message*` buffer |

### Primary agents

| Command | Does |
| --- | --- |
| `herdr-associate-agent` | bind an agent to the current buffer |
| `herdr-associate-project-agent` | bind an agent to the current project |
| `herdr-associate-workspace-agent` | bind an agent to the current editor workspace |
| `herdr-dissociate-agent` | clear the buffer's binding; `C-u` also clears the project's and workspace's |

### Dashboard

| Command | Key | Does |
| --- | --- | --- |
| `herdr-status` | | show the dashboard over every terminal of the core |
| `herdr-project-status` | | show the dashboard for the current project |
| `herdr-workspace-status` | | show the dashboard for a workspace: the terminals whose `ws` label names it, the current editor workspace by default |
| `herdr-status-toggle-project` | `p` | switch between a project or workspace dashboard and the global one |
| `herdr-status-switch` | | read a running agent and show it; `C-u` goes through `herdr-agent-switch` |
| `herdr-status-refresh` | `g` | list the core's terminals and redraw |
| `herdr-status-visit` | `RET` | show the row's agent or terminal, attaching it; `C-u` goes through `herdr-agent-switch` |
| `herdr-status-visit-other-window` | `o` | show the row's agent or terminal in another window |
| `herdr-status-new` | `n` | in the `Terminals` section start the user's shell in a new terminal where the row works, labelled with its workspace (`herdr-status-new-terminal`); elsewhere start the harness at point, or `herdr-status-new-harness`, there, and inside a herd's section the agent joins that herd |
| `herdr-status-new-choosing` | `N` | as `n`, reading the worktree of a terminal; for an agent, opens `herdr-status-new-menu` |
| `herdr-status-new-menu` | | sets up a new agent: harness (cycles on `-h`), name, worktree, `NAME=VALUE` environment, extra flags, and the harness's own `:flags`; `C-x s` / `C-x C-s` set / save them per harness; `n` or `N` starts it, `r` resumes a past session |
| `herdr-status-new-terminal` | | start the user's shell in a new terminal with the row's directory and `ws` label |
| `herdr-status-rename` | `R` | rename the agent at point, or set the `name` label of the plain terminal at point |
| `herdr-status-rename-afresh` | `M-R` | rename the agent at point to the name `herdr-agent-name-function` gives it now, offered for editing |
| `herdr-status-detach` | `d` | let go of the agent's or terminal's attachment and buffer; the terminal runs on |
| `herdr-status-stop` | `x` | stop the agent at point, or close the plain terminal at point, after confirmation |
| `herdr-status-close-terminal` | | close the terminal at point, or the region's, after confirmation: `terminal.kill` then `terminal.rm` |
| `herdr-status-restart` | `X` | stop the agent at point and resume its conversation in a fresh terminal, in the same directory and workspace; a herd member rejoins its herd |
| `herdr-status-branch` | `B` | branch the conversation of the agent at point into a new agent in the same directory and workspace |
| `herdr-status-resume` | `r` | read one of the harness's past sessions started in the row's directory or any worktree of its repository, by title and date with the worktree as annotation, and resume it in a new terminal there; `C-u` reads the harness |
| `herdr-status-toggle-expanded` | `e` | open every row `herdr-status-expanded-states` names, or close them all |
| `herdr-status-toggle-details` | `i` | show or hide agent metadata under expanded rows |
| `herdr-status-toggle-grouping` | `u` | draw the agent list in groups, or as one list |
| `herdr-status-group-by` | `U` | pick what the agent list groups by |
| `herdr-status-columns-menu` | `c` | choose the fields of `herdr-status-columns` the rows show, key by key, and apply them with `RET` |
| `herdr-status-pick-columns` | | pick the fields the rows show in one completing read |
| `herdr-status-filter` | `f` | choose what the agent list keeps, key by key, and apply it with `RET`: each field of `herdr-status-groups` keeps the values read for it, comma-separated, and each filter of `herdr-status-predicates` turns on and off |
| `herdr-status-add-filter` | | add any filter in `herdr-status-predicates` |
| `herdr-status-remove-filter` | | drop one filter |
| `herdr-status-clear-filters` | | drop every filter |
| `herdr-status-sort` | `O` | choose the columns of `herdr-status-sorts` the agent list orders by, in the order chosen, and whether it is reversed, and apply them with `RET` |
| `herdr-status-sort-by` | | order by one key in `herdr-status-sorts`; again to reverse |
| `herdr-status-sort-reverse` | | reverse the order |
| `herdr-status-sort-clear` | | return to the core's order |
| `herdr-status-dispatch` | `?` | open the dashboard menu |

### Herds

| Command | Key | Does |
| --- | --- | --- |
| `herdr-herd-dispatch` | `h` | open the herd menu |
| `herdr-herd-add` | `h a` | add the agent at point, or agents picked from the live ones, to a herd |
| `herdr-herd-add-many` | `h A` | add the rows the region covers, or agents picked from the live ones |
| `herdr-herd-start` | `h n` | start an agent in a herd where the agent at point works; `C-u` or `h -c n` makes it a child of a lead member |
| `herdr-herd-remove` | `h r` | take the agent at point out of its herd and tell the others |
| `herdr-herd-dissolve` | `h d` | take every member out of a herd, after confirmation |
| `herdr-herd-broadcast` | `h b` | send a prompt to every member that is not busy |
| `herdr-herd-announce` | `h R` | send every member the current roster |

### The herdr menu

`herdr-transient` opens a menu of herdr commands. Opened in the dashboard, its agent commands act
on the agent at point; elsewhere they read one.

| Key | Does | Key | Does |
| --- | --- | --- | --- |
| `N` | start a harness, reading its name | `R` | rename an agent |
| `c` | continue a harness's latest session | `j` | show an agent, attaching it first |
| `r` | resume a harness session by reference | `e` | send `Escape` to an agent |
| `P` | send a prompt | `RET` | send `Return` to an agent |
| `m` | `herdr-message-send` | `x` | stop an agent, without confirmation |
| `M` | `herdr-message-send-project-session` | `X` | stop every agent of the core, without confirmation |
| `b` | `herdr-message-send-primary-session` | `a` | `herdr-attach-agent` |
| `=` | `herdr-associate-agent` | `t` | `herdr-attach-plain-terminal` |
| `i` | `herdr-status` | `J` | `herdr-jump` |
| `w` | `herdr-workspace-status` | `Z` | `herdr-restart-server` |
| `I` | show an agent's harness and state in the echo area | `M-Z` | `herdr-update` |

`R` and `x` do what the same keys do in the dashboard.

## Keys

### Dashboard keys

`herdr-status-mode-map` inherits from `magit-section-mode-map`, so `TAB`, `C-<tab>`, `S-TAB`, `^`,
`M-n`, `M-p`, `1` to `4` and `M-1` to `M-4` work as in Magit. `n` and `p` are the dashboard's own.

| Key | Command |
| --- | --- |
| `?` | `herdr-status-dispatch` |
| `RET` | `herdr-status-visit` |
| `o` | `herdr-status-visit-other-window` |
| `n` | `herdr-status-new` |
| `N` | `herdr-status-new-choosing` |
| `R` | `herdr-status-rename` |
| `M-R` | `herdr-status-rename-afresh` |
| `d` | `herdr-status-detach` |
| `x` | `herdr-status-stop` |
| `X` | `herdr-status-restart` |
| `B` | `herdr-status-branch` |
| `r` | `herdr-status-resume` |
| `e` | `herdr-status-toggle-expanded` |
| `i` | `herdr-status-toggle-details` |
| `f` | `herdr-status-filter` |
| `O` | `herdr-status-sort` |
| `u` | `herdr-status-toggle-grouping` |
| `U` | `herdr-status-group-by` |
| `c` | `herdr-status-columns-menu` |
| `h` | `herdr-herd-dispatch` |
| `g` | `herdr-status-refresh` |
| `p` | `herdr-status-toggle-project` |
| `Z` | `herdr-restart-server` |
| `M-Z` | `herdr-update` |
| `q` | `herdr-status-quit` |

`s` and `m` are left free for memex.el, which binds them to its search and its menu when it is
installed. `herdr-status-dispatch` mirrors the keys above and closes on `?`.

### Message keys

| Where | Key | Does |
| --- | --- | --- |
| minibuffer (`herdr-message-minibuffer-map`) | `M-p`, `M-n` | earlier and later messages |
| | `C-c '` | `herdr-message-edit-from-minibuffer` |
| | `C-<return>` | `herdr-message-send-in-place` |
| `*herdr message*` (`herdr-message-mode-map`) | `C-c C-c` | `herdr-message-commit` |
| | `C-c C-k` | `herdr-message-cancel` |
| | `C-<return>` | `herdr-message-send-in-place` |
| cera field (`herdr-message-field-map` over cera's keys) | `RET`, `C-c C-c` | send |
| | `C-c C-k`, `C-g` | cancel |
| | `C-<return>` | `herdr-message-send-in-place` |
| | `C-r` | `herdr-message-history-recall` |

## User options

### Server options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-executable` | string | `"hc"` | the herdr-core executable |
| `herdr-socket-path` | file or nil | nil | the API socket; nil takes `$HC_SOCKET`, else the default core's socket |
| `herdr-project-root-function` | function | `herdr-project-root` | returns a directory's project root; the default asks projectile, then project.el |
| `herdr-auto-start-server` | boolean | t | start the core when none answers |
| `herdr-server-start-timeout` | number | 15.0 | seconds to wait for a started core |
| `herdr-request-timeout` | number | 5.0 | seconds to wait for a socket response |
| `herdr-reconnect-timeout` | number | 30 | seconds a core that went away has to answer again before Emacs stops waiting to follow its events |

The default core's socket is `$XDG_STATE_HOME/herdr-core/default/default.sock`; `XDG_STATE_HOME`
defaults to `~/.local/state`.

### Terminal and window options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-terminal-backend` | `auto`, `ghostel`, `vterm` or `eat` | `auto` | the emulator; `auto` takes the first installed |
| `herdr-attach-takeover` | boolean | t | whether an attachment types into and resizes its terminal; nil attaches with `hc attach --observe` |
| `herdr-attach-history` | natnum | 10000 | lines of history an attachment shows above the screen |
| `herdr-buffer-name-format` | string | `"*herdr %k: %t %w %b*"` | the name `herdr-default-buffer-name` gives: `%k` agent or terminal, `%t` terminal id, `%w` worktree, `%r` project, `%b` branch, `%l` label |
| `herdr-buffer-name-function` | function | `herdr-default-buffer-name` | names a buffer from the terminal's label, directory, terminal id and agent |
| `herdr-use-side-window` | boolean | t | show attached terminals in a side window |
| `herdr-window-side` | `left`, `right`, `top` or `bottom` | `right` | the side window's side |
| `herdr-window-width` | integer | 100 | body width of a left or right side window |
| `herdr-window-height` | integer | 20 | height of a top or bottom side window |
| `herdr-window-slot-base` | integer | 100 | first side-window slot attached terminals take |
| `herdr-display-buffer-action` | `display-buffer` action or nil | nil | replaces the side window when set |
| `herdr-report-focus-loss` | boolean | nil | report Emacs focus-out to Ghostel terminals |
| `herdr-terminal-quiet-exit-regexps` | list of regexps | detach and exited-terminal lines | CLI lines that end an attachment without a warning |
| `herdr-entry-label-decorations` | list of regexps | Oh My Pi's title preamble | taken off the front of a terminal title used as a label |

### Editor workspace options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-workspace-label-function` | function | `herdr-default-workspace-label` | the workspace label for a directory, which an agent started there carries as its `ws` label; the default is the directory's name |
| `herdr-current-workspace-label-function` | function | `herdr-default-current-workspace-label` | the current editor workspace's label; the default labels the current project |
| `herdr-agent-workspace-buffer-predicate` | function | `herdr-agent-workspace-buffer-p` | whether a buffer is in the current workspace; the default asks `persp-mode` |

### Agent options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-toggle-agent-display-action` | `display-buffer` action or nil | nil | where `herdr-toggle-agent` shows a terminal; nil leaves it to `display-buffer-alist` |
| `herdr-agent-preserve-draft` | boolean | t | keep a draft in an agent's prompt across a message: by the harness's `:stash` key, else in an attached terminal |
| `herdr-agent-prompt-marker` | regexp | a line opening with `❯`, `›`, `▌` or `>` | the start of an agent's input line on screen |
| `herdr-agent-prompt-rule` | regexp | a rule of eight or more dashes | what closes an agent's input box |
| `herdr-agent-prompt-clear` | string | `"\C-u"` | sent to clear an agent's input line |
| `herdr-agent-prompt-submit` | string | `"\r"` | sent to submit an agent's input line |
| `herdr-agent-key-delay` | number | 0.05 | seconds `herdr-agent-type-keys` waits after each key |
| `herdr-agent-name-function` | function | `herdr-agent-derive-name` | the name or title `R` offers an agent that has none; its slug is made unique before it is offered |
| `herdr-agent-title-function` | function | `identity` | the title an agent's name is shown by in rows, prompts and buffer names |
| `herdr-agent-name-stopwords` | list of strings | articles, prepositions, commit-type words | words dropped when a name is derived from a title |
| `herdr-agent-name-title-words` | natnum | 2 | title words a derived name keeps |

### Message options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-message-read-function` | function | `herdr-message-read-minibuffer` | where a message is written; `herdr-message-read-field` writes it in a cera field |
| `herdr-message-show-agent` | `focus`, t or nil | t | after sending: show the agent and go to its prompt, show it, or leave it |

### Dashboard options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-status-buffer-name` | string | `"*herdr-status*"` | the dashboard buffer's name |
| `herdr-status-buffer-name-function` | function | `herdr-status-default-buffer-name` | picks the dashboard buffer; `herdr-status-workspace-buffer-name` gives one per editor workspace |
| `herdr-status-display-action` | `display-buffer` action | reuse a window, else the selected one | how the dashboard is shown; nil defers to `display-buffer-alist` |
| `herdr-status-auto-refresh` | boolean | t | redraw on herdr events |
| `herdr-status-refresh-delay` | number | 0.4 | idle seconds before an event-driven redraw |
| `herdr-status-input-settle` | number | 1.0 | seconds without input before a background redraw |
| `herdr-status-new-harness` | string | `"claude"` | the harness `n` starts away from a row |
| `herdr-status-rename-prefill` | boolean | t | whether `R` starts from the agent's current name, as its title, or the plain terminal's `name` label |
| `herdr-status-sections` | list of `recent`, `herds`, `agents`, `terminals` | all four, in that order | the sections the dashboard draws, in order |
| `herdr-status-expanded-states` | list of strings | `("working")` | states whose rows are expanded when first drawn; nil starts all collapsed. A row opened or closed by hand keeps its state across redraws |
| `herdr-status-show-details` | boolean | nil | show metadata under expanded rows |
| `herdr-status-counted-states` | list of strings | `("working" "blocked")` | states the `Agents` heading counts |
| `herdr-status-state-order` | list of strings | `("working" "blocked" "idle" "done")` | the order states sort in |
| `herdr-status-sorts` | alist of `(NAME . FUNCTION)` | state, name, harness, terminal, model, context, updated, directory | keys `herdr-status-sort-by` offers |
| `herdr-status-groups` | alist of `(NAME . FUNCTION)` | project, directory, workspace, harness, model, state | units `herdr-status-group-by` offers, and the fields `f` filters by |
| `herdr-status-preview-lines` | integer | 16 | lines of recent output a preview shows; 0 turns previews off |
| `herdr-status-preview-read-lines` | integer | 160 | lines read to find them |
| `herdr-status-preview-ignore-regexps` | list of regexps | rules, prompts, status bars, tool calls | lines a preview drops |
| `herdr-status-preview-ttl` | number | 5 | seconds a preview is reused |
| `herdr-status-preview-markdown` | boolean | t | render previews with memex's markdown renderer where installed |
| `herdr-status-preview-status-regexp` | regexp | harness status and timing lines | lines drawn in `herdr-status-preview-status` |
| `herdr-status-preview-rule` | string | `"┃"` | drawn down a preview's left edge in the agent's colour |
| `herdr-status-preview-spacing` | natnum | 3 | pixels of space above a preview |
| `herdr-usage-model-token` | string | `"model"` | the terminal label the model column reads |
| `herdr-usage-effort-token` | string | `"effort"` | the terminal label the effort column reads |
| `herdr-usage-effort-levels` | list of strings | low, medium, high, xhigh, max | effort suffixes split off a reported model after a slash |
| `herdr-usage-context-token` | string | `"context"` | the terminal label the context column reads |
| `herdr-status-updated-formats` | cons of two format strings | `("%H:%M" . "%b %e")` | how the updated column draws a time from today, and an earlier one |
| `herdr-read-agent-name-width` | float or natnum | 0.4 | how wide a name may be while an agent is read: a share of the frame, or columns |

### Dashboard appearance

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-status-columns` | alist of `(FIELD . PLIST)` | terminal, project, branch, model, effort, context, updated, directory | the fields after the harness; plist keys `:value`, `:face`, `:width` |
| `herdr-status-workspace-columns` | list of fields | terminal, branch, model, effort, context, updated, directory | the fields of `herdr-status-columns` a project or workspace dashboard draws; `c` toggles them there |
| `herdr-status-global-columns` | list of fields | terminal, project, branch, model, effort, context, updated, directory | the fields a global dashboard draws; `c` toggles them there |
| `herdr-status-column-widths` | alist of `(FIELD . COLUMNS)` | `((project . 20) (branch . 20))` | the widest a field may be before it is cut |
| `herdr-status-name-width` | natnum or nil | nil | the widest a name may be; nil allows a third of the window |
| `herdr-status-echo-cut-fields` | boolean | t | echo a cut field's whole value as point crosses it |
| `herdr-status-field-glyphs` | alist of `(FIELD CANDIDATE...)` | Nerd Font, then Unicode, then ASCII | glyphs leading each field |
| `herdr-status-context-glyphs` | list of candidate lists | a pie filling in eighths | the context glyph for each step from an empty window to a full one |
| `herdr-status-nerd-font` | `auto`, t or nil | nil | whether Nerd Font glyphs are used; `auto` on graphical frames only |
| `herdr-status-harness-marks` | alist of `(HARNESS GLYPHS . FACE)` | marks for `claude`, `codex`, `omp` | the vendor mark before a harness |
| `herdr-status-state-glyph` | string or list | `"●"` | the state glyph |
| `herdr-status-state-glyphs` | alist of `(STATE . GLYPH)` | `(("idle" . "○"))` | per-state replacements for the state glyph |
| `herdr-status-state-faces` | alist of `(STATE . FACE)` | the four state faces | faces per state; others use `herdr-status-state-unknown` |
| `herdr-status-attached-glyph` | string or nil | `"•"` | marks rows Emacs has a buffer for; nil drops the column |
| `herdr-status-visibility-indicators` | sexp | nil | replaces `magit-section-visibility-indicators` in the dashboard |
| `herdr-status-left-fringe-width` | integer or nil | 13 | left fringe width in pixels on graphical frames |

### Herd options

| Option | Type | Default | Meaning |
| --- | --- | --- | --- |
| `herdr-agent-claude-projects-directory` | directory | `"~/.claude/projects/"` | where Claude Code keeps its sessions, read by resume |
| `herdr-agent-codex-directory` | directory | `"~/.codex/"` | where Codex keeps its sessions and their index |
| `herdr-agent-session-limit` | natnum | 200 | how many recent sessions of a harness resume looks through |
| `herdr-herd-notice-prefix` | string | `"[herd "` | opens a notice to members |
| `herdr-herd-busy-states` | list of strings | `("working" "blocked")` | states herd commands do not prompt into |
| `herdr-herd-protocol` | string | the protocol text | what a joining agent is told |
| `herdr-herd-command` | function, file or nil | finds `bin/herdr-herd` beside the package | the helper path agents are told; nil tells them none |

## Faces

| Face | Draws |
| --- | --- |
| `herdr-status-label` | an agent's name when Emacs has a buffer for it |
| `herdr-status-label-quiet` | a name Emacs has no buffer for |
| `herdr-status-attached` | the attached marker |
| `herdr-status-path` | directories |
| `herdr-status-meta` | terminal, branch and other trailing fields |
| `herdr-status-detail-key` | field names in expanded metadata |
| `herdr-status-active-filter` | active filters in the `Agents` heading |
| `herdr-status-preview-status` | a harness's status lines in a preview |
| `herdr-status-state-idle` | `idle` |
| `herdr-status-state-working` | `working` |
| `herdr-status-state-blocked` | `blocked`, and an unreachable core |
| `herdr-status-state-done` | `done` |
| `herdr-status-state-unknown` | any other state |
| `herdr-status-harness-claude` | the Claude Code mark |
| `herdr-status-harness-codex` | the Codex mark |
| `herdr-status-harness-omp` | the Oh My Pi mark |
| `herdr-status-nerd-glyph` | the size of Nerd Font glyphs, text size by default |

## Hooks

| Hook | Called with | Runs |
| --- | --- | --- |
| `herdr-buffer-functions` | the buffer | when a buffer starts showing a herdr terminal |
| `herdr-terminal-exit-functions` | the buffer, the process event | when an attached terminal ends on its own |
| `herdr-attach-functions` | the entry | before an entry is attached as a plain terminal; the first to return a buffer claims it |
| `herdr-terminal-focus-functions` | nothing, in the terminal buffer | once point is at the terminal's prompt |
| `herdr-status-updated-functions` | the entry | when the updated column is drawn or sorted; the first time wins over the revision the dashboard saw change |
| `herdr-usage-functions` | the entry | whenever an agent's model, effort or context is read; per key, the first answer wins over the terminal's labels |
| `herdr-entry-annotation-functions` | the entry | when a completion annotation is built; return a string to append |
| `herdr-session-functions` | nothing | to list the core's entries; default `herdr-agent-sessions` |
| `herdr-agent-event-functions` | server key, event type, agent entry | after each terminal event |
| `herdr-agent-reconnect-functions` | server key | once a core that went away answers again and its events are followed again |
| `herdr-send-context-functions` | the agent entry | to provide context; the first string wins |
| `herdr-message-compose-functions` | target, message, context | to build the prompt; the first string wins |
| `herdr-message-preface-functions` | the agent target | to add text between a quoted selection and the message; every string is kept, out of the history, and a message with one may be empty |
| `herdr-message-shown-functions` | the agent target, in the buffer written from | to say that buffer already shows the agent, which leaves its terminal alone |
| `herdr-status-sections-functions` | agents, widths | inside the dashboard, above `Recent` |
| `herdr-status-refresh-hook` | nothing, in the dashboard | after a redraw |
| `herdr-status-redraw-inhibit-functions` | nothing, in the dashboard | before a redraw; any non-nil answer defers it |
| `herdr-herd-protocol-functions` | the herd | when a member joins; return a paragraph to add |
| `herdr-agent-ready-functions` | the agent session | once an agent started without waiting is ready for a prompt |
| `herdr-herd-sent-functions` | the entry, the text | after each prompt a herd command sends |

## Variables

| Variable | Holds |
| --- | --- |
| `herdr-agent-harnesses` | harness descriptors keyed by kind: `claude`, `codex`, `pi`, `omp`; `:flags` lists the transient infixes `herdr-status-new-menu` offers for the harness, `:candidates` the functions completing their values |
| `herdr-status-predicates` | the dashboard's named filters: `project`, `workspace`, `attached` |
| `herdr-message-history` | messages sent to agents, most recent first |
| `herdr-entries-in-scope-function` | returns the entries a command reads a target from; the dashboard binds it to what it shows |
| `herdr-current-agent` | the current buffer's primary agent target, buffer-local |
| `herdr-terminal-id`, `herdr-terminal-server-key` | the terminal an attached buffer shows, buffer-local |

## Lisp interface

A *target* is `(SERVER-KEY . TERMINAL-ID)`. Functions that take a target resolve a nil one to the
agent attached to the current buffer, then a visible agent of the project, then the project's most
recent one.

### Agent functions

| Function | Does |
| --- | --- |
| `herdr-agent-start` | start a harness: `(KIND NAME &key server-key project-root workspace attach timeout-ms wait)` |
| `herdr-agent-continue` | continue a harness's latest session: `(KIND NAME &key ...)` |
| `herdr-agent-resume` | resume a session: `(KIND NAME REFERENCE &key ...)` |
| `herdr-agent-start-session` | start with explicit arguments: `(KIND NAME &key ... args)` |
| `herdr-agent-adopt` | take up a running agent: `(AGENT &key server-key attach display)` |
| `herdr-agent-detach` | let go of a session record, leaving the terminal running |
| `herdr-agent-stop`, `herdr-agent-stop-all` | end and remove an agent's terminal, or every agent's |
| `herdr-agent-switch` | show a target's buffer, attaching it first |
| `herdr-agent-rename` | rename a target: its `name` label takes a title's slug, and its `title` label the title as typed |
| `herdr-agent-name-slug`, `herdr-agent-title` | a title as a herdr agent name, and a name as its title |
| `herdr-agent-status` | a target's herdr record plus its adapter's `:status` fields |
| `herdr-agent-prompt` | send text as a prompt, keeping a draft where it can |
| `herdr-agent-send-text`, `herdr-agent-paste` | write text to the target's attached terminal, raw or as a paste |
| `herdr-agent-run` | paste text into the target's terminal and press `Return` |
| `herdr-agent-close-terminal` | end a terminal's program and remove the terminal |
| `herdr-agent-send-keys`, `herdr-agent-type-keys` | send key names at once, or one at a time |
| `herdr-agent-escape`, `herdr-agent-newline` | send `Escape` or `Return` |
| `herdr-agent-read`, `herdr-agent-draft` | a target's visible screen, or the draft in its prompt |
| `herdr-agent-list` | the agents the core reports |
| `herdr-agent-find`, `herdr-agent-resolve-session` | the session record for a target |
| `herdr-agent-register-harness` | add or replace a harness descriptor |
| `herdr-agent-register-adapter`, `herdr-agent-unregister-adapter`, `herdr-agent-adapter` | manage adapters |
| `herdr-agent-set-adapter-state` | store an adapter's own state on a session |

### Entries and terminals

| Function | Does |
| --- | --- |
| `herdr-terminals` | the core's live terminal records |
| `herdr-terminal-entries` | every terminal as an entry: `terminal_id`, `workspace_id` from the `ws` label, `name`, `agent` for an agent, `cwd`, `tokens` holding the labels |
| `herdr-agents`, `herdr-agent-get` | the terminals running agents as entries, or one terminal's entry |
| `herdr-sessions` | the entries `herdr-session-functions` report, agents by default |
| `herdr-read-agent`, `herdr-read-entry` | read an agent or an entry with completion |
| `herdr-visit` | show an entry, attaching it first |
| `herdr-attach-entry`, `herdr-attach-terminal` | attach an entry, or a terminal id |
| `herdr-attach-command` | the `hc attach` command line an attachment runs |
| `herdr-terminal-buffer` | the live buffer showing a terminal |
| `herdr-entry-label`, `herdr-entry-directory` | an entry's name and working directory |
| `herdr-workspace-label`, `herdr-current-workspace-label` | the `ws` label for a directory, and for the current editor workspace |
| `herdr-terminal-submit`, `herdr-terminal-text` | paste a command into a terminal and press `Return`, or read its screen and history, through the core |
| `herdr-terminal-goto-prompt`, `herdr-terminal-screen` | go to an attached terminal's prompt, or read its screen |
| `herdr-terminal-send`, `herdr-terminal-paste` | type or paste into an attached terminal |
| `herdr-request`, `herdr-subscribe` | call a socket method, or follow the terminal events applied to their records, optionally told when the core ends the subscription |
| `herdr-socket-file`, `herdr-server-key` | the socket Emacs talks to, and its canonical identity |

`herdr-api.el` defines one `herdr-api-` function per herdr-core socket API method, generated from
`hc schema`.

### Dashboard and herds

| Function | Does |
| --- | --- |
| `herdr-status-entry-at-point`, `herdr-status-target-at-point` | the row at point, as an entry or a target |
| `herdr-status-agent-row` | draw an agent on the dashboard's columns |
| `herdr-status-request-refresh` | schedule a coalesced redraw of every dashboard |
| `herdr-status-redraw-cached` | redraw every dashboard from its last fetch |
| `herdr-status-cached-agents`, `herdr-status-visible-agents` | the last redraw's agents, all or filtered |
| `herdr-status-harness-glyph` | a harness's vendor mark |
| `herdr-usage`, `herdr-usage-reported` | an agent's model, effort and context, as answered or as its labels report them |
| `herdr-usage-figure`, `herdr-usage-parse`, `herdr-usage-count`, `herdr-usage-share` | write and read a context figure such as `136k/200k` |
| `herdr-status-label` | an agent's name in the dashboard's colour: foreground, attached or neither |
| `herdr-status-state-mark` | an agent's state glyph in its state's colour, two columns wide |
| `herdr-herds`, `herdr-herd-member-entries`, `herdr-herd-of-entry` | herds and their members |
| `herdr-herd-enlist` | put an agent being started in a herd and welcome it once it is ready |
| `herdr-herd-notice` | a one-line notice to a herd member |
| `herdr-herd-terminals` | every live terminal as an entry, the source herds are read from |

## Files and buffers

| Path or buffer | Holds |
| --- | --- |
| `herdr-agent-names-file` | the titles named agents go by, kept by harness session; `herdr/agent-names.eld` under `user-emacs-directory` by default |
| `bin/herdr-herd` | the helper herd members run: `list`, `members`, `peers`, `of`, `join`, `leave`, `say`, `tell` |
| `*herdr-status*` | the dashboard, named by `herdr-status-buffer-name` |
| `*herdr message*` | a message being written in full |
| `*herdr-errors*` | CLI errors and output from failed Ghostel attachments |
| `*herdr-update*` | `hc update` run by `herdr-update` |
| `*herdr agent: TERMINAL WORKTREE BRANCH*` | an attached agent's terminal, as `*herdr agent: t7 fix-parser main*`; `*herdr terminal: …*` for a plain terminal |
