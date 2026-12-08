# herdr.el

Control persistent herdr-core (`hc`) terminals from Emacs.

## About

herdr.el is an Emacs client for herdr-core, the persistent terminal server driven by `hc`. The core
owns processes and their terminals, each addressed by an id such as `t7`; Emacs is the window
manager and attaches terminal buffers to them. A terminal and its Emacs buffer are two views of one
process, so killing the buffer, detaching, or restarting Emacs leaves the process running, and
attaching again picks it up where it was.

On top of attachment, herdr.el manages coding agents such as Claude Code, Codex, Pi and Oh My Pi.
It starts, continues and resumes them in terminals labelled with their editor workspace, sends
them messages that carry the region or line at point, tracks the agent you work with in each
editor workspace, and lists every agent and terminal in a Magit-style dashboard. Agents can also form a *herd*, a named group whose
members know each other and talk through the `herdr` CLI.

Reach for it when agents or long-running terminals should outlive your Emacs session, when several
agents run across projects and you want one place to see and steer them, or when you want to hand
an agent the code in front of you without copying it.

## Installation

herdr.el needs Emacs 29.1 or newer and the herdr-core `hc` executable on `PATH` or named by
`herdr-executable`. It attaches through whichever of Ghostel, vterm or Eat
you have installed, and the `bin/herdr-herd` helper that herd members run needs `python3`.

On Emacs 30 or newer, install it with `use-package`:

```elisp
(use-package herdr
  :vc (:url "https://github.com/srnnkls/herdr.el" :rev :newest)
  :bind (("C-c h" . herdr-transient)))
```

On Emacs 29, run `M-x package-vc-install RET https://github.com/srnnkls/herdr.el RET`.

On Doom Emacs, add this to `packages.el`; `bin` carries the helper herd members run:

```elisp
(package! herdr :recipe (:host github :repo "srnnkls/herdr.el" :files (:defaults "bin")))
```

herdr.el itself binds no global key. The agent commands work best on keys of their own, for example:

```elisp
(keymap-global-set "s-c" #'herdr-toggle-agent)
(keymap-global-set "s-m" #'herdr-message-send)
```

## Getting started

Open a file in a git project and run `M-x herdr-project-status`. The dashboard lists the agents
herdr reports for this project, and there are none yet.

Press `N` and pick `claude`, or another harness you have installed. herdr.el starts the core if
none is running and starts the agent in a new terminal labelled `ws=` the project's workspace.
Emacs attaches the agent's terminal and shows it in a side window, in a buffer named
`*herdr agent: t7 app main*`: the terminal, its worktree, and its branch. The dashboard redraws,
and the agent appears under `Agents` with its state, harness, terminal, branch and directory.

Select a few lines in a source file and run `herdr-message-send`. It reads a message in the
minibuffer and sends it with the file name, the line range and the selected lines. The agent's
terminal comes up with the cursor at its prompt.

`herdr-toggle-agent` hides the terminal and shows it again. Kill the buffer, or quit Emacs, and the
agent keeps running in herdr; `herdr-toggle-agent` offers it again and attaches it. In the
dashboard, `d` on the agent's row lets go of its terminal and leaves it running, and `x` stops it.

## Commands

The menu `herdr-transient` reaches most of these. The last column gives the dashboard's key.

| Command | Does | Dashboard |
| --- | --- | --- |
| [`herdr-status`](REFERENCE.md#dashboard) | open the dashboard over every terminal of the core | |
| [`herdr-project-status`](REFERENCE.md#dashboard) | open the dashboard for the current project | `p` |
| [`herdr-workspace-status`](REFERENCE.md#dashboard) | open the dashboard for the current editor workspace's `ws` label | |
| [`herdr-transient`](REFERENCE.md#the-herdr-menu) | open the menu of herdr commands | |
| [`herdr-toggle-agent`](REFERENCE.md#the-agent-at-hand) | show this workspace's agent, or hide the one on screen | |
| [`herdr-switch-agent`](REFERENCE.md#the-agent-at-hand) | pick an agent of this workspace and go to its prompt | |
| [`herdr-message-send`](REFERENCE.md#messages-and-context) | write to the agent at hand, with the context at point | |
| [`herdr-send`](REFERENCE.md#messages-and-context) | send the context at point to the agent at hand | |
| [`herdr-attach-agent`](REFERENCE.md#attaching) | attach a running agent's terminal | `RET` |
| [`herdr-attach-plain-terminal`](REFERENCE.md#attaching) | attach a terminal that runs no agent | `RET` |
| [`herdr-jump`](REFERENCE.md#attaching) | go to any running agent, attaching it if needed | |
| [`herdr-herd-dispatch`](REFERENCE.md#herds) | put agents in herds and prompt a herd | `h` |

[REFERENCE.md](REFERENCE.md) lists every command, key, option, face and hook.

## Concepts

| Term | Meaning |
| --- | --- |
| *core* | the running herdr-core server; it owns the terminals and outlives Emacs |
| *terminal* | one program the core runs, addressed by its id such as `t7`, carrying labels |
| *workspace* | the editor workspace a terminal belongs to, kept as its `ws` label |
| *agent* | a coding assistant running in a terminal, with a name and a state such as `idle` or `working` |
| *harness* | the program an agent runs: `claude`, `codex`, `pi` or `omp` out of the box |
| *attachment* | an Emacs buffer showing a terminal; closing it leaves the terminal running |
| *editor workspace* | the unit your editor groups buffers in, such as a perspective or a tab |
| *foreground agent* | the agent a workspace writes to without asking: the one used most recently |
| *primary agent* | an agent bound to a buffer, project or workspace for the `-primary-session` commands |
| *herd* | a named group of agents that know each other's names |

[GUIDE.md](GUIDE.md#how-herdrel-works) explains how these fit together.

## Works with

Each of these is optional, and herdr.el runs without any of them.

- [cera](https://github.com/srnnkls/cera), write into a temporary field in another buffer. With
  `herdr-message-read-function` set to `herdr-message-read-field`, a message is written in a field
  under the lines it is about.
- [memex.el](https://github.com/srnnkls/memex.el), search indexed agent conversation history. It
  binds `s` (search) and `m` (memex menu) in the dashboard, adds `v` (transcript) to
  `herdr-transient`, and renders agent previews as markdown.
- [limen](https://github.com/srnnkls/limen), an Emacs interface for agents. It registers
  [adapters](GUIDE.md#adapters) that give agents editor context, and adds an inbox section to the
  dashboard.
- [scholia](https://github.com/srnnkls/scholia), annotations as work items. It sends annotations
  to herdr agents and terminals.

## Documentation

- [GUIDE.md](GUIDE.md) covers attaching, starting and messaging agents, the dashboard, herds and
  editor workspaces, starting at [How herdr.el works](GUIDE.md#how-herdrel-works).
- [REFERENCE.md](REFERENCE.md) lists every command, key, user option, face, hook and Lisp entry
  point.

## Development

```sh
eask install-deps --dev
mise run test                   # compile and run every suite, plus the herd helper
mise run check                  # the same, then the lints
```

CI runs the suites on Ubuntu and macOS with Emacs 29.1, 30.1 and 31.1, plus a soft-failing Emacs
snapshot, and runs Eask's `checkdoc`, `declare`, `package`, `indent`, `regexps` and `keywords`
lints with `--strict`.

Where the code lives:

- `herdr-core.el`: the socket client, the event stream, and starting the core.
- `herdr-api.el`: one wrapper per herdr-core API method, generated by `tools/herdr-api-gen.el`
  from `hc schema`. Regenerate it after an `hc` upgrade instead of editing it.
- `herdr.el`: attaching terminals, buffer names and windows, reading entries.
- `herdr-terminal.el`: reading and driving an attached terminal, per backend.
- `herdr-agent.el`: the agent lifecycle, adapters, messages, context, and the agent at hand.
- `herdr-usage.el`: an agent's model, effort and context, and the functions answering them.
- `herdr-status.el`: the dashboard.
- `herdr-herd.el` and `bin/herdr-herd`: herds.
- `herdr-transient.el`: the `herdr-transient` menu.

## License

herdr.el is GPL-3.0-or-later; see [LICENSE](LICENSE).
