# The herdr.el guide

Every command, key, option and hook is listed in [REFERENCE.md](REFERENCE.md). This guide explains
how they work together, in the order you are likely to need them.

## Contents

- [How herdr.el works](#how-herdrel-works)
- [The server](#the-server)
- [Attaching terminals](#attaching-terminals)
- [Starting agents](#starting-agents)
- [The agent at hand](#the-agent-at-hand)
- [Writing to agents](#writing-to-agents)
- [The dashboard](#the-dashboard)
- [Changing the dashboard's columns](#changing-the-dashboards-columns)
- [Herds](#herds)
- [Editor workspaces](#editor-workspaces)
- [Building on herdr.el](#building-on-herdrel)
- [When something looks wrong](#when-something-looks-wrong)
- [Where to look next](#where-to-look-next)

## How herdr.el works

herdr-core keeps terminals alive in a server process, and herdr.el lets Emacs look into them. A
few terms carry the model:

- The *core* is the running herdr-core server, driven from a shell with `hc`. It owns every
  terminal and the process in it, and it keeps running when Emacs exits. Emacs talks to one core.
- A *terminal* is one program the core runs, addressed by its id, such as `t7`. Terminals form no
  layout: Emacs is the window manager, and an attached terminal is an Emacs buffer like any other.
- A terminal carries *labels*, key-value pairs the core keeps with it. Its `ws` label names the
  editor workspace it belongs to, and its `name` label the name it goes by. An agent's hook names
  the conversation the agent runs with `session.id`, `session.path` (its transcript),
  `session.source` (why the harness started it) and `session.agent`; restarting, branching and
  kept names follow that conversation.
- An *agent* is a coding assistant running in a terminal that reports its state to the core. herdr
  reports its name, its state (`idle`, `working`, `blocked` or `done`) and its working directory.
  A terminal reporting no state is a plain terminal.
- A *harness* is the program an agent runs, such as `claude` or `codex`. herdr.el knows how to
  start, continue and resume each registered harness.
- An *attachment* is an Emacs buffer that shows a terminal through a terminal emulator (Ghostel,
  vterm or Eat). The buffer runs `hc attach --history N tN`; the terminal itself stays in the core.
- A *target* names one terminal: the core's socket paired with the terminal's id. Lisp functions
  that act on an agent take a target.

Emacs talks to the core over its JSON socket. It lists terminals, sends prompts and keys, and
subscribes to terminal events so the dashboard and its own bookkeeping follow what happens in the
core.

The core stays in charge of process lifetime and terminal input. Killing an attached buffer, or
detaching it, never stops the process behind it. Only stopping an agent or closing its terminal
does.

## The server

herdr.el talks to the core listening on `herdr-socket-path`. Left nil, the socket is `$HC_SOCKET`
when that is set, else the default core's socket,
`$XDG_STATE_HOME/herdr-core/default/default.sock`, with `XDG_STATE_HOME` defaulting to
`~/.local/state`. `herdr-executable` names the `hc` binary.

Starting an agent starts the core when none answers, as `hc server start` detached from Emacs, so
the core outlives Emacs like one started from a shell. `herdr-auto-start-server` turns that off,
and `herdr-server-start-timeout` bounds the wait. Other commands start nothing: the dashboard
notes a core that does not answer in its `Agents` heading.

### Restarting and updating the core

`herdr-restart-server` restarts the core with its existing environment; running programs stay
alive and every terminal keeps its id. `herdr-update` runs `hc update` in `*herdr-update*`, where
its questions can be answered; it swaps the `hc` binary and restarts the core, its terminals
running on. The dashboard and the herdr menu bind both, to `Z` and `M-Z`.

A restart ends the core's event subscriptions. Emacs notices, waits up to
`herdr-reconnect-timeout` seconds for the core to answer on the same socket, and follows its
events again; `herdr-agent-reconnect-functions` run then. An attachment's `hc attach` ends with
the old process, and the terminal is attached again from the dashboard or `herdr-jump`.

## Attaching terminals

| Command | Offers |
| --- | --- |
| `herdr-attach-agent` | the core's agents |
| `herdr-attach-plain-terminal` | the core's terminals that run no agent |
| `herdr-jump` | every running agent, attaching it if Emacs has no buffer for it |

An agent is attached through its lifecycle record, so Emacs remembers it as an agent and not only
as a terminal. A terminal running no agent is attached as a plain terminal.

### Buffers and windows

A buffer's name says whether an agent or a plain terminal runs there, then the terminal's id, the
worktree and the git branch it works in, as in `*herdr agent: t7 app-wt main*`.
`herdr-buffer-name-format` rearranges these and adds the project (`%r`) or the terminal's label
(`%l`); `herdr-buffer-name-function` replaces the naming outright. Two terminals that would share a
name get a counter.

Attached terminals open in a side window on the right, each in its own slot so several sit side
by side. `herdr-window-side`, `herdr-window-width`, `herdr-window-height` and
`herdr-window-slot-base` shape the side window. Set `herdr-use-side-window` to nil to leave
placement to `display-buffer-alist` or a popup framework, or set `herdr-display-buffer-action` to
a `display-buffer` action of your own.

`herdr-terminal-backend` picks the terminal emulator. The default, `auto`, takes the first of
Ghostel, vterm and Eat that is installed.

### Input and focus

With `herdr-attach-takeover` on, the default, an attachment types into its terminal and gives it
its size. Set to nil, attachments run `hc attach --observe`: the buffer watches the terminal and
neither types into it nor resizes it.

With Ghostel, an Emacs window losing focus is not reported to the process by default, because
the core's own client does not report focus again until its own focus changes, and the agent would
believe nobody is looking. `herdr-report-focus-loss` reports it anyway.

`herdr-attach-history` is how many lines of a terminal's history an attachment shows above its
screen.

### When an attachment fails

With Ghostel, an attachment that ends with an error from the CLI raises an Emacs warning naming the
terminal and the reason. The last 16,384 characters of the terminal's output are kept in
`*herdr-errors*` before Ghostel deletes the buffer. Lines matching
`herdr-terminal-quiet-exit-regexps`, such as a detach or a terminal whose process exited, end the
attachment without a warning.

A terminal whose working directory no longer exists, such as a removed worktree, is attached with
the buffer's `default-directory` left where it was, and a message says so.

## Starting agents

`herdr-transient` offers three ways to start an agent, each reading a harness and a name:

| Key | Does |
| --- | --- |
| `N` | start a new session of the harness |
| `c` | continue the harness's most recent session |
| `r` | resume a session by the reference the harness uses |

A name is lowercase letters, digits, `-` and `_`, starting with a letter and at most 32
characters. An empty name becomes `agent`, and a name already in use gets a numeric suffix.

The agent starts as one terminal of the core, in the current project, labelled `ws` with the
`herdr-workspace-label` of the project, or with the workspace a caller names. Emacs attaches the
terminal and shows it.

In the dashboard, `n` starts the harness of the row at point, or `herdr-status-new-harness` away
from a row, in that row's directory and workspace; in a workspace dashboard away from a row, in
that workspace. In the `Terminals` section it starts the user's shell instead, as a plain terminal
labelled with the same workspace. `N` also asks for the worktree, and for an agent the harness.
Neither waits for the agent to be ready, so Emacs stays responsive while it boots.

From Lisp:

```elisp
(herdr-agent-start "claude" "review" :project-root "~/src/app/")
(herdr-agent-continue "codex" nil)
(herdr-agent-resume "claude" "api" "0b3f…")
```

### Harnesses

`herdr-agent-harnesses` lists the harnesses herdr.el can start: `claude` (Claude Code), `codex`,
`pi` and `omp` (Oh My Pi). Each descriptor maps the actions `start`, `continue`, `resume` and,
where the harness can, `branch` to the harness's own command-line arguments. Register another one
with `herdr-agent-register-harness`:

```elisp
(herdr-agent-register-harness
 "aider"
 :label "Aider"
 :arguments '((start)
              (continue "--continue")
              (resume "--resume" :reference)))
```

`:reference` stands for the session reference `resume` reads. `:stash`, where a harness has one,
is the raw key that sets its prompt's draft aside until the next message is submitted; `claude`
has `"\C-s"`.

### Stopping and detaching

Detaching lets go of the terminal: Emacs kills the buffer and releases its own state, and the
agent keeps running. Stopping ends the agent's terminal in the core and removes it.

| Action | Dashboard | Menu | Lisp |
| --- | --- | --- | --- |
| detach | `d` | | `herdr-agent-detach` |
| stop, after confirmation | `x` | | |
| stop | | `x` | `herdr-agent-stop` |
| stop every agent of the core | | `X` | `herdr-agent-stop-all` |

On a plain terminal `x` closes it, after confirmation, as `herdr-status-close-terminal` does. The
menu's `x` and `X` act without asking.

## The agent at hand

Commands that do not ask which agent to use take the *foreground agent* of the current editor
workspace: the agent of this workspace you used most recently from Emacs, which selecting its
window counts as, then the first agent in the workspace. Where the
workspace runs no agent, the agent used most recently anywhere stands in, and failing that the
command asks.

| Command | Does |
| --- | --- |
| `herdr-toggle-agent` | show the workspace's agent, or hide the agent on screen |
| `herdr-switch-agent` | pick one of the workspace's agents and go to its prompt |
| `herdr-next-agent`, `herdr-previous-agent` | make the next or previous agent the foreground one |
| `herdr-message-send` | write to the foreground agent |
| `herdr-send` | send the context at point to the foreground agent |

`herdr-toggle-agent` hides an agent's window when one is on the frame and keeps its buffer. When
none is on screen, it shows the agent this workspace attached and used most recently. A workspace
holding no attached agent offers the agents running in it, or in the current project, or
anywhere; with no agent running at all, it offers to start a harness in the workspace. The
current workspace never changes: the agent comes to you. The terminal goes out through
`display-buffer`, so your editor's popup rules place it unless `herdr-toggle-agent-display-action`
says otherwise, and the cursor lands at the agent's prompt.

With a prefix argument, `herdr-toggle-agent`, `herdr-message-send` and `herdr-send` read the agent
instead, and `herdr-switch-agent` offers every running agent.

`herdr-next-agent` and `herdr-previous-agent` step through the workspace's agents in the order
herdr lists them and report which one is now in front; the next message goes there.

## Writing to agents

`herdr-message-send` reads a message and sends it with the context at point. In a file, the
context is the active region, or the current line:

````text
Please make this return early.

---
Emacs context
file: /home/you/src/app/server.py:40-52
mode: python-mode

```
def handle(request):
    ...
```
````

The message comes first, then a `---` barrier, then the context. A buffer that visits no file
contributes no context unless a function on `herdr-send-context-functions` provides some.

A region selected when the message is begun is quoted in the message itself, under what you wrote,
so the prompt keeps what it was about. A file is named relative to the agent's directory, or in
full outside it; a buffer visiting no file goes unnamed:

````text
Why does this return early?

src/app/server.py:40-52
```
def handle(request):
    ...
```
````

Where the context goes under the barrier, it quotes the region already and the message stands
alone. A function on `herdr-message-compose-functions` that carries the context some other way,
such as an agent's prompt hook, gets the quote under its prompt.

### Where the message is written

By default the message is read in the minibuffer, where `M-p` brings back earlier messages. Two
keys change what happens next:

| Key | Does |
| --- | --- |
| `C-c '` | move the draft to a `*herdr message*` buffer, where `C-c C-c` sends and `C-c C-k` discards |
| `C-<return>` | send without moving the cursor to the agent |

With [cera](https://github.com/srnnkls/cera) installed, set `herdr-message-read-function` to
`herdr-message-read-field` to write the message in a field directly under the region or line it
is about. `RET` or `C-c C-c` sends, `C-c C-k` or `C-g` cancels, and `C-<return>` sends in place.
The field is marked with the vendor glyph of the harness it writes to, in that harness's colour.
A buffer that a process writes into, such as a terminal, still uses the minibuffer.

After sending, `herdr-message-show-agent` decides what happens to the agent's terminal: `t`,
the default, shows it and keeps the cursor where it was, `focus` shows it and moves the cursor to
its prompt, and nil leaves it alone. A terminal Emacs has no buffer for is attached first.

### Keeping a half-written prompt

A prompt sent through herdr is appended to whatever the agent's input line already holds. When
the agent's harness has a stash key, herdr.el presses it and `C-u`, which tells herdr-core the
draft is gone so it does not hold the message for it, then sends the message with `hc send`; the
harness puts the draft back by itself. An agent that is blocked on a dialog is refused instead,
since typing would answer the dialog. For a harness without one, when Emacs has
the agent's terminal attached and its input line holds a draft, herdr.el clears the line, sends
the message, and types the draft back afterwards. `herdr-agent-preserve-draft` turns both off.
`herdr-agent-prompt-marker` and `herdr-agent-prompt-rule` describe where a harness's input line
starts and ends on screen, and `herdr-agent-prompt-clear` and `herdr-agent-prompt-submit` are the
keys that clear and submit it.

### Sending context without a message

`herdr-send` sends the context at point to the foreground agent as it stands. Here any buffer
contributes its region or line, with a `buffer:` line in place of `file:` where no file is
visited.

### Picking the agent by scope

The scoped commands name where to pick the agent from. The ones that read offer completion even
for a single candidate; the `recent` ones take the agent used most recently in that scope without
asking.

| Scope | Message, pick | Message, most recent | Context only, pick | Context only, most recent |
| --- | --- | --- | --- | --- |
| every agent | `herdr-message-send-session` | `herdr-message-send-recent-session` | `herdr-send-session` | `herdr-send-recent-session` |
| current project | `herdr-message-send-project-session` | `herdr-message-send-recent-project-session` | `herdr-send-project-session` | `herdr-send-recent-project-session` |
| current workspace | `herdr-message-send-workspace-session` | `herdr-message-send-recent-workspace-session` | `herdr-send-workspace-session` | `herdr-send-recent-workspace-session` |

Project scope compares the roots `herdr-project-root-function` returns, so linked worktrees are
separate projects here. Workspace scope compares `herdr-current-workspace-label` with the
`herdr-workspace-label` of each agent's directory, and also counts agents whose buffer belongs to
the current workspace.

### Primary agents

A *primary agent* is bound to a buffer, a project or an editor workspace, and
`herdr-message-send-primary-session` and `herdr-send-primary-session` write to it. The buffer's
binding wins over the project's, which wins over the workspace's. With no binding, the first use
reads an agent and binds it to the current project.

| Command | Binds |
| --- | --- |
| `herdr-associate-agent` | the current buffer |
| `herdr-associate-project-agent` | the current project |
| `herdr-associate-workspace-agent` | the current editor workspace |
| `herdr-dissociate-agent` | clears the buffer's binding; with a prefix argument, the project's and workspace's too |

Bindings last for the Emacs session and drop out when their agent is gone.

## The dashboard

`M-x herdr-status` opens a dashboard over every terminal of the core. It takes over the selected
window the way `magit-status` does; `herdr-status-display-action` changes that. `M-x
herdr-project-status` opens the same dashboard limited to the current project, and `M-x
herdr-workspace-status` one limited to a workspace: the terminals whose `ws` label names the
current editor workspace. `p` switches between a scoped dashboard and the global one. The header
line says which scope is showing.

The dashboard is built from sections, top to bottom:

| Section | Holds |
| --- | --- |
| sections other packages insert | for example limen's inbox |
| `Recent` | agents in the order you used them, when there are any |
| `Herds` | one collapsible entry per herd, when any agent is in one |
| `Agents` | the agent list, with its count, state summary, grouping, order and filters in the heading, and a note when the core is unreachable |
| `Terminals` | the terminals that run no agent |

In a project or workspace view, every section keeps only the terminals in its scope.

Sections work as in Magit: `TAB` toggles one, `S-TAB` cycles all of them, and `M-1` to `M-4` set
the level for the whole buffer. `n` and `p` belong to the dashboard, so move between sections with
`M-n` and `M-p`.

### Reading a row

```text
• ● api-review   claude  ▣ t7  ⎇ feat/hooks  ◆ opus  ◔ 561k/1M  /src/app
  ○ docs         codex   ▣ t9  ⎇ main                            /src/app
```

A row starts with `herdr-status-attached-glyph` when Emacs has a buffer for the agent, then the
state glyph in the state's colour (hollow for `idle`), the name, and the harness behind its vendor
mark. Then come the terminal, the project in a global view, the git branch, the model, the
reasoning effort it answers at, the share of its context window the agent holds, when it last
changed, and the directory. A column no row has a value for takes no room. A plain terminal's row
has no state and no harness.

The directory is the core's report of where the terminal's foreground process sits when it gives
one, otherwise the directory the terminal opened in. An agent that moves itself into a worktree
therefore moves its row, its project scope and its buffer's `default-directory` with it.

A name longer than `herdr-status-name-width` is cut; nil, the default, allows a third of the
window. Any cut field shows its whole value in the echo area when point crosses it.

### Expanding a row

`TAB` on a row expands it into a preview of what the agent last said: the tail of its recent
output, without the harness's rules, prompt, status bar and tool calls. `herdr-status-preview-lines`
lines are shown, and 0 turns previews off. With memex.el installed, an agent's preview renders as
markdown; a plain terminal's scrollback is drawn as it came. Rows of agents in a state listed in
`herdr-status-expanded-states`, `working` by default, start expanded the first time they are
drawn, and `e` opens or closes all of them. After that a row stays as you left it: every core event
redraws the dashboard, and a section opened or closed by hand keeps that state across the redraw.

`i` also shows each expanded agent's metadata: its terminal, workspace, labels, the session the
harness reports, and whatever fields the harness's adapter reports.

### Acting on a row

| Key | Does |
| --- | --- |
| `RET` | show the agent or terminal, attaching it first |
| `C-u RET` | show it through `herdr-agent-switch` |
| `o` | show it in another window |
| `R` | rename an agent, or set a plain terminal's `name` label |
| `M-R` | rename an agent to a freshly derived name |
| `d` | detach: Emacs lets go of the terminal, which runs on |
| `x` | stop the agent, or close the plain terminal, after confirmation |
| `X` | restart the agent in a fresh terminal, resuming its conversation |
| `B` | branch the agent's conversation into a new agent |
| `r` | resume one of the harness's past sessions in a new terminal |
| `n`, `N` | start an agent where the row works; in `Terminals`, a shell |
| `h` | open the herd menu |

`?` opens a menu of these keys and `q` quits the dashboard.

`R` on an agent without a name offers one, and `M-R` offers any agent a fresh one: `herdr-agent-name-function` derives it from the agent's
repository and the task its terminal title shows, as in `memex-incremental-index`, and makes it
unique among the core's agents. herdr takes lowercase names only, so a title given or typed is
renamed to its slug, `Index Work` to `index-work`, and the title as typed goes to the terminal's
`title` label, where every view shows it while the name is still its slug. A name with no title of
its own is shown as `herdr-agent-title-function` makes it.

### Filtering, ordering and grouping

`c`, `f` and `O` open menus that hold a choice until it is made: each key changes it, the menu
stays open, `RET` applies it and `C-g` drops it. `DEL` empties it.

`c` shows and hides the fields of `herdr-status-columns`. A project or workspace dashboard draws
the fields of `herdr-status-workspace-columns` and a global one those of
`herdr-status-global-columns`, so the project shows only where the rows span several; `c` changes
the list of the dashboard it runs in.

`f` lists the fields of `herdr-status-groups` - project, directory, workspace, harness, model and
state - and the named filters. A field's key reads the values to keep, comma-separated, among
those of the section at point, so filtering inside a herd asks about that herd; an agent passes
when it holds one of them. The named filters keep the current project, the current editor
workspace (the terminals whose `ws` label names it), or the agents Emacs has a buffer for. Filters
combine, stay through a refresh, and are listed in the `Agents` heading.

Each named filter is an entry of `herdr-status-predicates`, and adding an entry adds a filter to
the menu:

```elisp
(add-to-list 'herdr-status-predicates
             (cons 'nameless
                   (lambda ()
                     (lambda (entry) (null (alist-get 'name entry))))))
```

The outer function runs when the filter is applied and may prompt. It returns a predicate of one
entry, or nil to add nothing.

`O` orders the agent list by the keys of `herdr-status-sorts` - state, name, harness, terminal,
model, context, updated and directory - in the order they are chosen, each one ordering what the
ones before it leave tied, and `r` reverses it. States sort in `herdr-status-state-order`.

`u` draws the agent list in groups and `U` picks what to group by: project, directory, workspace,
harness, model or state, from `herdr-status-groups`. A collapsed group stays collapsed through a
refresh.

Filters, order and grouping belong to one dashboard buffer. With `herdr-status-buffer-name-function`
set to `herdr-status-workspace-buffer-name`, each editor workspace keeps a dashboard of its own.

### Refreshing

`g` lists the core's terminals and redraws. Core events redraw a live dashboard after
`herdr-status-refresh-delay` seconds of idle time, but never sooner than `herdr-status-input-settle`
seconds after the last keystroke; `herdr-status-auto-refresh` turns that off.
A preview costs one request per row and is reused for `herdr-status-preview-ttl` seconds; adapter
fields cost one request per row and are reused until the next fetch.

### The dashboard as a picker

Commands that read an agent, such as `herdr-attach-agent`, the message commands, and the menu,
offer the same rows the dashboard draws: state, name, harness with its mark, branch, terminal, and
where the agent works, written `project:checkout` for a linked worktree. The agent you used most
recently comes first. A name longer than `herdr-read-agent-name-width` is cut in the row and still
matches in full.

Run from inside the dashboard, these commands offer what point stands in: one herd's members, a
group, the recent agents, or an inserted section. Elsewhere in the dashboard they offer the agents
the scope and filters leave. `herdr-status-switch` reads an agent this way and shows it.

## Changing the dashboard's columns

The fields after the harness come from `herdr-status-columns`. Each entry names a field and says
how to compute it. This one appends a `host` column read from a label of the terminal:

```elisp
(add-to-list 'herdr-status-columns
             `(host :value ,(lambda (entry)
                              (alist-get 'host (alist-get 'tokens entry))))
             t)
(add-to-list 'herdr-status-global-columns 'host t)
(add-to-list 'herdr-status-workspace-columns 'host t)
```

A dashboard draws a field only when its scope's list, `herdr-status-workspace-columns` or
`herdr-status-global-columns`, names it.

- `:value` is a function of the entry, or of the entry and the redraw's context plist. It returns
  the text, or nil for none.
- `:face` is the face the text is drawn in, `herdr-status-meta` by default.
- `:width` is `shared`, the default, to align the field across rows, or `own` to give each row the
  width of its own value.

Values come from three places. `terminal` is the terminal's id. `project`, `branch` and
`directory` are computed from the working directory. `model`, `effort` and `context` are the
agent's usage, read with `herdr-usage`: a function on `herdr-usage-functions` answers first, and
the entry's `tokens`, the terminal's labels, stand in for what none answers;
`herdr-usage-model-token`, `herdr-usage-effort-token` and `herdr-usage-context-token` name them.
`updated` is the time the dashboard saw the agent's revision change, drawn by
`herdr-status-updated-formats`; a function on `herdr-status-updated-functions` answering with a
time for an entry overrides that. A model reported as `Opus 5.5/high` is split into model and
effort when the suffix is one of `herdr-usage-effort-levels`. Any program that reaches the core can
set labels of its own for a column to show.

| To change | Set |
| --- | --- |
| the widest a field may be | `herdr-status-column-widths`, an alist of `(FIELD . COLUMNS)` |
| the glyph leading a field | `herdr-status-field-glyphs`, candidates in order of preference |
| the context glyph as the window fills | `herdr-status-context-glyphs`, one candidate list per step |
| whether Nerd Font glyphs are used | `herdr-status-nerd-font` |
| the state glyph | `herdr-status-state-glyph` and `herdr-status-state-glyphs` |
| the harness marks | `herdr-status-harness-marks` |
| whether a cut value is echoed | `herdr-status-echo-cut-fields` |

A glyph setting lists candidates, and the first one the display can draw wins, so a terminal
without the Unicode shapes falls back to ASCII. An empty candidate draws the field without a
glyph. The dashboard draws Unicode shapes out of the box; with a Nerd Font installed, set
`herdr-status-nerd-font` to `auto` for its glyphs, and give `herdr-status-nerd-glyph` a `:height`
below 1.0 where they sit larger than the text.

## Herds

A *herd* is a named group of agents that know each other's terminals and reach one another with
the `hc` CLI. `h` in the dashboard opens the herd menu:

| Key | Does |
| --- | --- |
| `a` | add the agent at point to a herd, or name a new one |
| `A` | add several: the rows the region covers, or agents picked from the live ones |
| `n` | start a new agent in a herd, where the agent at point works |
| `-c` | with `n`, start it as a child of a lead member |
| `r` | take the agent at point out of its herd |
| `d` | dissolve a herd, leaving its agents running |
| `b` | send one prompt to every member that is not busy |
| `R` | send the roster again, after membership changed |

A joining agent receives `herdr-herd-protocol`, any paragraphs from
`herdr-herd-protocol-functions`, the path of the helper script, and the live roster. The members
already there get a one-line notice:

```text
[herd refactor] memex-index (claude, t7) joined.
```

Leaving sends the same kind of notice. A notice opens with `herdr-herd-notice-prefix`, so an agent
or a hook can tell it from a task. Nothing is written into the agent's project, so every harness
joins on the same terms.

An agent in a state listed in `herdr-herd-busy-states`, `working` or `blocked` by default, is
skipped and named instead of being interrupted mid-turn.

Members address each other by terminal id, which every `hc` command takes and the roster lists
beside each member's name:

```text
  t7       memex-index (claude)
```

Joining renames no agent; a member keeps the name it had.

`n` in the dashboard, with point inside a herd's section, starts the new agent in that herd: it is
drawn there at once and gets the roster once herdr-core reports it ready.

### A lead hears from its children

`herdr-herd-start` with a prefix argument, or `h -c n` in the menu, reads a lead among the herd's
members and starts the new member as a child of the lead's terminal. herdr-core then types a note
into the lead whenever the child finishes a turn, gets stuck or blocked, or exits. The child
outlives its lead. Without the prefix or the switch a member has no parent, and nobody is told.

### Membership lives in herdr-core

A member's terminal carries the label `herd`, naming its herd. Agents join, leave and read herds
with the same CLI they use for everything else, with no editor running:

```console
$ hc label $HC_TERMINAL_ID herd=refactor   # join
$ hc ls --label herd=refactor              # the members
$ hc label $HC_TERMINAL_ID herd=           # leave
```

A herd exists as long as some live terminal carries it, and the label lasts as long as the
terminal.

`bin/herdr-herd` wraps these calls for agents. Every terminal argument defaults to
`$HC_TERMINAL_ID`, so an agent talks about itself without arguments:

```console
$ herdr-herd join refactor
$ herdr-herd peers
$ herdr-herd say "rebased onto main, your turn"
$ herdr-herd tell t7 "the index tests pass again"
```

A message sent from inside a terminal arrives as `<hc from="t3 name">…</hc>`, so the receiver
knows who wrote it. The roster gives the script's absolute path, so agents need no `PATH` setup.
`herdr-herd-command` controls that path, and nil leaves agents only the plain `hc` commands. The
script needs `python3`, and `hc` on `PATH` or in `$HC_BIN_PATH`.

## Editor workspaces

A terminal belongs to the editor workspace its `ws` label names; the core keeps no workspaces of its
own. Three functions line the labels up with the workspaces your editor keeps:

- `herdr-workspace-label-function` names the workspace a directory's terminals belong in; an agent
  started there is labelled with it. The default uses the directory's own name; an editor that
  groups work its own way returns the name of the workspace that owns the directory.
- `herdr-current-workspace-label-function` names the editor workspace you are in. The default uses
  the current project. `herdr-workspace-status` shows the dashboard of that workspace.
- `herdr-agent-workspace-buffer-predicate` says whether a buffer belongs to the current editor
  workspace. The default asks `persp-mode`, which Doom's workspaces are built on, where it is
  loaded, and counts every buffer otherwise.

`herdr-buffer-functions` sees every buffer that starts showing a terminal, so an editor can claim
it for the workspace its `ws` label names:

```elisp
(add-hook 'herdr-buffer-functions
          (lambda (buffer)
            (when-let* ((id (buffer-local-value 'herdr-terminal-id buffer))
                        (entry (ignore-errors (herdr-agent-get id)))
                        (workspace (alist-get 'workspace_id entry)))
              (my-workspace-add-buffer workspace buffer))))
```

## Building on herdr.el

### Adapters

An adapter customizes how one harness runs under Emacs, for example to hand it editor context or
a transport of its own. Register one function per harness:

```elisp
(herdr-agent-register-adapter "claude" #'my-claude-adapter)
(herdr-agent-adapter "claude")                     ; the registered function
(herdr-agent-unregister-adapter "claude" #'my-claude-adapter)
```

The adapter is called with the agent's session record, a phase, and the phase's context:

| Phase | Called | Returns |
| --- | --- | --- |
| `:prepare` | before the terminal is created | environment entries for the terminal, or nil |
| `:arguments` | with the harness's complete argument list | a replacement list, or nil |
| `:adopted` | with the herdr agent record, when Emacs takes up a running agent | ignored |
| `:attached` | once the terminal is attached locally, before herdr confirms anything | ignored |
| `:status` | when the agent's status is asked for | an alist of extra fields, or nil |
| `:detach` | when Emacs lets go of the agent | ignored |

`:detach` releases only what the adapter owns and must be safe to call again. A session keeps the
adapter it first ran with until it is cleaned up. Registering the same function again does
nothing, registering a different one for the same harness signals an error, and unregistering
refuses while a live session holds the adapter. Keep adapter state on the session with
`herdr-agent-set-adapter-state`; herdr.el does not look at it.

Adapters reach the host through `herdr-agent-resolve-session`, `herdr-agent-list`,
`herdr-agent-send-text`, `herdr-agent-prompt`, `herdr-agent-adopt` and the `herdr-agent-session-`
accessors. `herdr-agent-event-functions` sees every terminal event after herdr.el has updated its own
records.

### Hooks and extension points

| To | Use |
| --- | --- |
| provide the context a message carries | `herdr-send-context-functions` |
| build the prompt a message becomes | `herdr-message-compose-functions` |
| set text just above the message | `herdr-message-preface-functions` |
| keep an agent's terminal hidden when the buffer shows the agent | `herdr-message-shown-functions` |
| claim an entry before it is attached as a plain terminal | `herdr-attach-functions` |
| act on every buffer that starts showing a terminal | `herdr-buffer-functions` |
| act on every terminal that ends on its own | `herdr-terminal-exit-functions` |
| act once the core answers again after a restart | `herdr-agent-reconnect-functions` |
| run code once point is at a terminal's prompt | `herdr-terminal-focus-functions` |
| add text to completion annotations | `herdr-entry-annotation-functions` |
| add a section to the dashboard | `herdr-status-sections-functions` |
| act after the dashboard redraws | `herdr-status-refresh-hook` |
| hold off a redraw while something covers the dashboard | `herdr-status-redraw-inhibit-functions` |
| add paragraphs to the herd protocol | `herdr-herd-protocol-functions` |
| observe prompts herd commands send | `herdr-herd-sent-functions` |

A section function receives the agent entries and the column widths of the redraw. It draws
agents on the dashboard's columns with `herdr-status-agent-row`, and inserts nothing when it has
nothing to show. When its data changes it calls
`herdr-status-request-refresh`, which schedules one coalesced redraw.

`herdr-status-entry-at-point` returns the agent or terminal row at point, so a command of your own can
act on it, for example to attach into a workspace of your choosing. `herdr-status-cached-agents`
and `herdr-status-visible-agents` return the entries of the last redraw without another request.

`herdr-api.el` wraps every method of the herdr-core socket API, one function per method, generated
from `hc schema`, for anything the commands do not cover.

## When something looks wrong

- `no terminal backend: install ghostel, vterm or eat`: install one of them, or set
  `herdr-terminal-backend`.
- `no herdr socket at …` or `no herdr server answering on …`: start the core with `hc server
  start`, or leave `herdr-auto-start-server` on so starting an agent starts it; check
  `herdr-socket-path` and `$HC_SOCKET`. `herdr executable not found` means `herdr-executable`
  names nothing on `PATH`.
- The `Agents` heading says `core unreachable`: the socket exists but no core answers. Start it
  with `hc server start`.
- An attached terminal ignores typing: it was attached with `herdr-attach-takeover` nil, which
  runs `hc attach --observe`. Attach it again with the option on.
- An agent stays unfocused after its window lost focus in Emacs: keep
  `herdr-report-focus-loss` nil.
- An attachment closed with a warning: read `*herdr-errors*` for the CLI's reason and the output
  that preceded it.
- Boxes appear instead of glyphs in the dashboard: set `herdr-status-nerd-font` back to nil, or
  install a Nerd Font.
- A message arrived glued to text already in the agent's prompt: for a harness without a stash
  key, Emacs only preserves a draft for a terminal it has attached. Attach the agent, or clear its
  prompt first.
- An agent is missing from the project or workspace view: its working directory belongs to another
  project, or its `ws` label names another workspace. Switch to the global view with `p`.

## Where to look next

- [REFERENCE.md](REFERENCE.md) lists every command, key, option, face and hook.
- [README.md](README.md) has installation and a first session.
- `hc --help` and `hc schema` cover the core, its CLI and its socket API.
