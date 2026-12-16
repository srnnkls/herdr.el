;;; herdr.el --- Control persistent herdr terminal workspaces -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (transient "0.13.0") (magit-section "4.0.0"))
;; Keywords: terminals, tools, processes
;; URL: https://github.com/srnnkls/herdr.el

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; herdr-core (`hc') runs a persistent server that owns terminals and
;; exposes a newline-delimited JSON socket API.  This package speaks that
;; API and attaches the core's terminals into Emacs terminal buffers, so
;; an hc terminal and an Emacs buffer are two views of one process.
;;
;;   M-x herdr-attach-agent            attach a running agent's terminal
;;   M-x herdr-attach-plain-terminal   attach a terminal running no agent
;;
;; Every API method has a wrapper in herdr-api.el.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'format-spec)

(defconst herdr-version "0.1.0"
  "Herdr package version.")
(require 'subr-x)
(require 'herdr-core)
(require 'herdr-api)
(require 'herdr-terminal)

(declare-function ghostel-exec "ext:ghostel" (buffer program &optional args identity))
(declare-function ghostel--copy-all-text "ext:ghostel-module" (term))
(defvar ghostel--term)
(declare-function eat-mode "ext:eat" ())
(declare-function eat-exec "ext:eat" (buffer name command startfile switches))
(declare-function vterm "ext:vterm" (&optional buffer-name))
(defvar vterm-shell)
(defvar ghostel-mode-hook)
(defvar ghostel-exit-functions)
(defvar vterm-buffer-name)
(defvar eat-term-name)

(defcustom herdr-terminal-backend 'auto
  "Terminal emulator used for attached herdr terminals.
`auto' picks the first of ghostel, vterm or eat that is available."
  :type '(choice (const :tag "Auto-detect" auto)
                 (const ghostel)
                 (const vterm)
                 (const eat))
  :group 'herdr)

(defcustom herdr-attach-takeover t
  "Whether attaching claims input of the terminal.
Nil attaches to watch only: the Emacs buffer neither types into the
terminal nor resizes it."
  :type 'boolean
  :group 'herdr)

(defcustom herdr-buffer-name-format "*herdr %k: %t %w %b*"
  "Format of the name `herdr-default-buffer-name' gives a terminal buffer.
%k is what runs there, `agent' or `terminal'; %t the terminal's id; %w the
worktree and %r the project it belongs to; %b the git branch; %l the
terminal's label.  A spec with nothing to say drops out together with
the space before it."
  :type 'string
  :group 'herdr)

(defcustom herdr-buffer-name-function #'herdr-default-buffer-name
  "Function naming the Emacs buffer of an attached terminal.
Called with the terminal's label, the directory it works in, its
terminal id and the agent running there; all but the label may be nil."
  :type 'function
  :group 'herdr)

(defcustom herdr-use-side-window t
  "Whether attached terminals are shown in a side window.
Nil shows them like any other buffer, which leaves the placement to
`display-buffer-alist' or a popup framework."
  :type 'boolean
  :group 'herdr)

(defcustom herdr-window-side 'right
  "Side of the frame attached terminals are shown on."
  :type '(choice (const left) (const right) (const top) (const bottom))
  :group 'herdr)

(defcustom herdr-window-width 100
  "Body width of attached terminal windows on the left or right side."
  :type 'integer
  :group 'herdr)

(defcustom herdr-window-height 20
  "Height of attached terminal windows on the top or bottom side."
  :type 'integer
  :group 'herdr)

(defcustom herdr-window-slot-base 100
  "First side-window slot attached terminals may claim.
Other packages should use distinct side-window slots to avoid
replacing attached terminals."
  :type 'integer
  :group 'herdr)

(defcustom herdr-display-buffer-action nil
  "Display action used when a command shows an attached terminal buffer.
When set it replaces the side window built from `herdr-window-side'
and friends."
  :type '(choice (const :tag "Side window" nil) sexp)
  :group 'herdr)

;;;; Snapshot helpers

(defun herdr-terminals ()
  "Return the live herdr-core terminals."
  (alist-get 'terminals (herdr-api-terminal-list)))

(defvar herdr-agent-harnesses
  '(("claude" :label "Claude Code"
     :arguments ((start) (continue "--continue")
                 (resume "--resume" :reference)
                 (branch "--resume" :reference "--fork-session"))
     :flags (("-m" "model" "--model=")
             ("-p" "permission mode" "--permission-mode="
              :choices ("manual" "acceptEdits" "auto" "plan" "dontAsk"
                        "bypassPermissions"))
             ("-f" "effort" "--effort=" :choices ("low" "medium" "high" "xhigh" "max"))
             ("-a" "agent" "--agent=")
             ("-d" "skip permission checks" "--dangerously-skip-permissions"))
     :candidates (("--model=" . herdr-agent-claude-models)
                  ("--agent=" . herdr-agent-claude-agents))
     :sessions herdr-agent-claude-sessions
     :stash "\C-s")
    ("codex" :label "Codex"
     :arguments ((start) (continue "resume" "--last")
                 (resume "resume" :reference)
                 (branch "fork" :reference))
     :flags (("-m" "model" "--model=")
             ("-p" "profile" "--profile=")
             ("-s" "sandbox" "--sandbox="
              :choices ("read-only" "workspace-write" "danger-full-access"))
             ("-a" "approval" "--ask-for-approval=" :choices ("on-request" "never"))
             ("-c" "config" "--config=" :multi-value repeat))
     :candidates (("--model=" . herdr-agent-codex-models)
                  ("--profile=" . herdr-agent-codex-profiles))
     :sessions herdr-agent-codex-sessions)
    ("pi" :label "Pi"
     :arguments ((start) (continue "--continue")
                 (resume "--session" :reference)
                 (branch "--fork" :reference))
     :flags (("-m" "model" "--model=")
             ("-t" "thinking" "--thinking="
              :choices ("off" "minimal" "low" "medium" "high" "xhigh"))))
    ("omp" :label "Oh My Pi"
     :arguments ((start) (continue "--continue")
                 (resume "--session" :reference)
                 (branch "--fork" :reference))
     :flags (("-m" "model" "--model=")
             ("-t" "thinking" "--thinking="
              :choices ("off" "minimal" "low" "medium" "high" "xhigh" "max")))
     :candidates (("--model=" . herdr-agent-omp-models))))
  "Harness descriptors keyed by Herdr agent kind.
`:arguments' says how the harness starts, continues and resumes, and
how it branches a copy of a session under a new one, where it can;
`:flags', where given, are transient infix specifications of the
harness's own options, which `herdr-status-new-menu' offers once the
harness is chosen; their keys stay clear of the menu's own `-h', `-n',
`-w', `-e' and `-x';
`:candidates', where given, maps a flag's argument to a function of the
agent's directory returning the values offered for it, while any other
may be typed;
`:sessions', where given, is a function of a directory returning the
sessions started there, newest first, as lists of the reference `resume'
takes, a title or nil, and the time the session was last written.
`:stash', where given, is the raw bytes of the key that sets aside the
draft in the harness's prompt, which the harness puts back once the next
message is submitted.")

(defcustom herdr-agent-app-kinds '(("claude-code" . "claude"))
  "Harness kinds of the apps that name themselves otherwise in their status.
Each entry maps the `app' a program reports to herdr-core to the kind
`herdr-agent-harnesses' knows it by."
  :type '(alist :key-type string :value-type string)
  :group 'herdr)

(defun herdr--terminal-agent-name (terminal)
  "Return the harness kind TERMINAL runs, as its status or argv names it."
  (let ((name (or (alist-get 'app (alist-get 'status terminal))
                  (when-let* ((program (car (alist-get 'argv terminal))))
                    (file-name-nondirectory program)))))
    (or (cdr (assoc name herdr-agent-app-kinds)) name)))

(defconst herdr--agent-session-labels
  '(session.id session.path session.source session.agent)
  "Terminal labels an agent's hook sets to name the conversation it runs.")

(defun herdr--terminal-entry (terminal)
  "Return herdr-core TERMINAL as a herdr entry.
Its `ws' label names the workspace it belongs to, as `workspace_id'.
`pane_id' repeats the terminal's address.  Only a terminal running an
agent names one as its `agent'.  The `session.' labels an agent's hook
sets on its terminal make up its `agent_session', as
`herdr--labelled-agent-session' reads them, and stay out of `tokens'.
`parent' is the address of the terminal it was started from, if any."
  (let* ((address (alist-get 'address terminal))
         (status (alist-get 'status terminal))
         (labels (alist-get 'labels terminal))
         (title (alist-get 'title terminal))
         (agent (and (herdr--terminal-agent-p terminal)
                     (herdr--terminal-agent-name terminal))))
    `((terminal_id . ,address)
      (pane_id . ,address)
      (workspace_id . ,(alist-get 'ws labels))
      (name . ,(or (alist-get 'name labels) (alist-get 'name terminal)))
      (agent . ,agent)
      (display_agent . ,agent)
      (title . ,(alist-get 'title status))
      (terminal_title . ,title)
      (terminal_title_stripped . ,title)
      (agent_status . ,(or (alist-get 'state status) "unknown"))
      (interactive_ready . ,(and status t))
      (state_change_seq . ,(alist-get 'turn terminal))
      (revision . ,(or (alist-get 'status_ms terminal) 0))
      (agent_session . ,(herdr--labelled-agent-session labels agent))
      (tokens . ,(seq-remove (lambda (label)
                               (memq (car label) herdr--agent-session-labels))
                             labels))
      (cwd . ,(alist-get 'cwd terminal))
      (parent . ,(alist-get 'parent terminal))
      (foreground_cwd . ,(alist-get 'cwd (alist-get 'foreground terminal))))))

(defun herdr--labelled-agent-session (labels agent)
  "Return the agent session terminal LABELS name, or nil without a `session.id'.
AGENT is the harness the terminal runs, answering for a missing
`session.agent'.  The session's `value' is its id, `path' its
transcript, and `start' the reason the harness gave for starting it."
  (let ((label (lambda (key)
                 (let ((value (alist-get key labels)))
                   (and (stringp value) (not (string-empty-p value)) value)))))
    (when-let* ((id (funcall label 'session.id)))
      (let ((agent (or (funcall label 'session.agent) agent)))
        (seq-filter #'cdr
                    `((source . ,(if agent (concat "herdr:" agent) "herdr"))
                      (agent . ,agent)
                      (kind . "id")
                      (value . ,id)
                      (path . ,(funcall label 'session.path))
                      (start . ,(funcall label 'session.source))))))))

(defun herdr--terminal-agent-p (terminal)
  "Return non-nil when TERMINAL runs an agent.
It does once it reports its status, when a template started it, and
from its start when its program is a harness `herdr-agent-harnesses'
knows."
  (or (alist-get 'status terminal)
      (alist-get 'template terminal)
      (when-let* ((program (car (alist-get 'argv terminal))))
        (assoc (file-name-nondirectory program) herdr-agent-harnesses))))

(defun herdr-agents ()
  "Return the herdr-core terminals running agents, as agent entries."
  (mapcar #'herdr--terminal-entry
          (cl-remove-if-not #'herdr--terminal-agent-p (herdr-terminals))))

(defun herdr-agent-get (target)
  "Return the agent entry of the herdr-core terminal TARGET."
  (herdr--terminal-entry (herdr-api-terminal-get target)))

(defun herdr-terminal-entries ()
  "Return every herdr-core terminal as an entry."
  (mapcar #'herdr--terminal-entry (herdr-terminals)))

(defcustom herdr-workspace-label-function #'herdr-default-workspace-label
  "Function returning the workspace a directory's terminals belong in.
It is called with a directory and returns the workspace's label, which
a terminal started there carries as its `ws' label.  An editor that
groups work into workspaces of its own should return the name of the
one owning the directory, so the two line up."
  :type 'function
  :group 'herdr)

(defun herdr-default-workspace-label (directory)
  "Return the workspace label for DIRECTORY: its own name."
  (file-name-nondirectory (directory-file-name (expand-file-name directory))))

(defun herdr-workspace-label (directory)
  "Return the workspace label DIRECTORY's terminals belong in."
  (funcall herdr-workspace-label-function directory))

(defun herdr-default-current-workspace-label ()
  "Return the workspace label for the current buffer's project."
  (let* ((directory (or (and buffer-file-name
                             (file-name-directory buffer-file-name))
                        default-directory))
         (project (condition-case nil
                      (funcall herdr-project-root-function directory)
                    (file-error nil))))
    (herdr-workspace-label (or project directory))))

(defcustom herdr-current-workspace-label-function
  #'herdr-default-current-workspace-label
  "Function returning the current editor workspace label."
  :type 'function
  :group 'herdr)

(defun herdr-current-workspace-label ()
  "Return the current editor workspace label."
  (funcall herdr-current-workspace-label-function))

(defun herdr-terminal-submit (terminal command)
  "Paste COMMAND into herdr-core TERMINAL and press Enter."
  (herdr-api-terminal-send terminal command))

(defun herdr-terminal-text (terminal &optional lines)
  "Return the screen of herdr-core TERMINAL as text, under LINES of history."
  (alist-get 'text (herdr-api-terminal-read terminal :lines lines)))

;;;; Attaching terminals

(defun herdr--backend ()
  "Return the terminal backend used for attached terminals."
  (if (eq herdr-terminal-backend 'auto)
      (cond ((or (featurep 'ghostel) (locate-library "ghostel")) 'ghostel)
            ((or (featurep 'vterm) (locate-library "vterm")) 'vterm)
            ((or (featurep 'eat) (locate-library "eat")) 'eat)
            (t (signal 'herdr-error
                       (list "no terminal backend: install ghostel, vterm or eat"))))
    herdr-terminal-backend))

(defcustom herdr-attach-history 10000
  "Lines of a terminal's history an attachment shows above its screen."
  :type 'natnum
  :group 'herdr)

(defun herdr-attach-command (terminal-id &optional observe)
  "Return the command attaching TERMINAL-ID.
OBSERVE attaches to watch only, never typing or resizing."
  `(,herdr-executable "attach" "--history" ,(number-to-string herdr-attach-history)
                      ,@(and observe '("--observe"))
                      ,terminal-id))

(defun herdr--terminal-exec (buffer program args)
  "Run PROGRAM with ARGS inside BUFFER and return the buffer used."
  (herdr--terminal-exec-1 buffer program args))

(defun herdr--terminal-exec-1 (buffer program args)
  "Run PROGRAM with ARGS inside BUFFER using the configured backend."
  (pcase (herdr--backend)
    ('ghostel
     (require 'ghostel)
     (let ((ghostel-mode-hook (cons #'herdr--watch-ghostel-exit ghostel-mode-hook)))
       (ghostel-exec buffer program args))
     buffer)
    ('vterm
     (require 'vterm)
     (let ((vterm-buffer-name (buffer-name buffer))
           (vterm-shell (mapconcat #'shell-quote-argument (cons program args) " ")))
       (when (buffer-live-p buffer) (kill-buffer buffer))
       (save-window-excursion (vterm vterm-buffer-name))))
    ('eat
     (require 'eat)
     (with-current-buffer buffer
       (let ((eat-term-name "xterm-256color"))
         (unless (derived-mode-p 'eat-mode) (eat-mode))
         (eat-exec buffer (buffer-name buffer) program nil args)))
     buffer)))

(defun herdr--git-line (directory &rest arguments)
  "Return the single line git prints for ARGUMENTS in DIRECTORY, or nil."
  (when (and directory (file-directory-p directory))
    (let ((default-directory (file-name-as-directory directory)))
      (with-temp-buffer
        (when (eq 0 (ignore-errors (apply #'process-file "git" nil t nil arguments)))
          (let ((line (string-trim (buffer-string))))
            (unless (string-empty-p line) line)))))))

(defun herdr--git-head-file (directory)
  "Return the HEAD file of the repository holding DIRECTORY, or nil.
A linked worktree keeps a `.git' file naming its own git directory."
  (when-let* (((and directory (file-directory-p directory)))
              (root (locate-dominating-file directory ".git"))
              (dot-git (expand-file-name ".git" root)))
    (if (file-directory-p dot-git)
        (expand-file-name "HEAD" dot-git)
      (with-temp-buffer
        (insert-file-contents-literally dot-git)
        (when (looking-at "gitdir: *\\(.+\\)")
          (expand-file-name "HEAD" (expand-file-name (match-string 1) root)))))))

(defun herdr-directory-branch (directory)
  "Return the git branch checked out in DIRECTORY, or its commit when detached.
Read straight from the repository's HEAD file, literally, rather than
asked of git, so a dashboard can afford it once per row."
  (when-let* ((head (herdr--git-head-file directory))
              ((file-readable-p head)))
    (with-temp-buffer
      (insert-file-contents-literally head)
      (let ((line (string-trim (buffer-substring (point-min) (line-end-position)))))
        (cond
         ((string-prefix-p "ref: refs/heads/" line)
          (substring line (length "ref: refs/heads/")))
         ((string-prefix-p "ref: " line) (substring line (length "ref: ")))
         ((string-match-p "\\`[0-9a-f]\\{40,\\}\\'" line) (substring line 0 7)))))))

(defun herdr-repository-root (directory)
  "Return the main checkout of the repository DIRECTORY belongs to, or nil.
A linked worktree answers with the checkout it was made from, so every
checkout of one repository is one project - which is what an editor
holding a workspace per repository already means by the word.  Inside a
`herdr-prefetch-rounds' run a root not known yet is nil, and git is
asked for it without waiting."
  (when-let* ((key (herdr--repository-key directory)))
    (let ((cached (gethash key herdr--repository-roots 'missing)))
      (cond
       ((not (eq cached 'missing)) cached)
       (herdr--request-recording
        (condition-case nil
            (herdr--round-lookup (list 'herdr-repository-root key) 'roots
                                 (lambda (callback errback)
                                   (herdr-repository-root-async key callback errback)))
          (error nil)))
       (t
        (herdr--remember-repository-root
         key (herdr--git-line directory "rev-parse" "--git-common-dir")))))))

(defun herdr-directory-project (directory)
  "Return the name of the project DIRECTORY belongs to.
Inside a git repository that is the main checkout's directory name, so
a linked worktree is named after the project rather than after itself.
Elsewhere it is the `herdr-workspace-label' of DIRECTORY."
  (if-let* ((root (herdr-repository-root directory)))
      (file-name-nondirectory root)
    (herdr-workspace-label directory)))

(defun herdr-directory-worktree (directory)
  "Return the name of the git checkout DIRECTORY belongs to, or nil.
A linked worktree answers with its own name, not its main checkout's."
  (when-let* (((and directory (file-directory-p directory)))
              (root (locate-dominating-file directory ".git")))
    (file-name-nondirectory (directory-file-name root))))

(defun herdr-default-buffer-name (label &optional directory terminal agent)
  "Return the buffer name for terminal LABEL working in DIRECTORY.
TERMINAL is its terminal id and AGENT what runs there;
`herdr-buffer-name-format' lays them out, so the terminal reads as
*herdr agent: t7 app main*."
  (let ((name (format-spec
               herdr-buffer-name-format
               `((?k . ,(if agent "agent" "terminal"))
                 (?t . ,(or terminal ""))
                 (?w . ,(or (and directory (herdr-directory-worktree directory)) ""))
                 (?r . ,(or (and directory (herdr-directory-project directory)) ""))
                 (?b . ,(or (and directory (herdr-directory-branch directory)) ""))
                 (?l . ,(or label ""))))))
    (replace-regexp-in-string " +\\([*]?\\)\\'" "\\1"
                              (replace-regexp-in-string "  +" " " name))))

;;;; Windows

(defvar-local herdr--window-slot nil
  "Side-window slot this attached terminal owns.")

(defun herdr--window-slot (buffer)
  "Return the side-window slot BUFFER owns, claiming a free one if needed."
  (or (buffer-local-value 'herdr--window-slot buffer)
      (let ((taken (delq nil (mapcar (lambda (other)
                                       (buffer-local-value 'herdr--window-slot other))
                                     (buffer-list))))
            (slot herdr-window-slot-base))
        (while (memq slot taken) (cl-incf slot))
        (with-current-buffer buffer (setq herdr--window-slot slot)))))

(defun herdr-display-buffer (buffer)
  "Show BUFFER and return its window.
Attached terminals go to their own slot of the `herdr-window-side'
side window, so several of them sit next to each other instead of
replacing one another.

`display-buffer-in-side-window' dedicates that window to the terminal on
its own, weakly.  Dedicating it strongly instead keeps `\[kill-buffer]'
from finding the window another buffer, which is an error rather than a
fallback."
  (cond
   (herdr-display-buffer-action (display-buffer buffer herdr-display-buffer-action))
   ((not herdr-use-side-window)
    (let ((window (display-buffer buffer)))
      (when window (select-window window))
      window))
   (t
    (let* ((display-buffer-alist
            `((,(regexp-quote (buffer-name buffer))
               (display-buffer-in-side-window)
               (side . ,herdr-window-side)
               (slot . ,(herdr--window-slot buffer))
               ,@(if (memq herdr-window-side '(left right))
                     `((window-width
                        . ,(lambda (window)
                             (let ((delta (- herdr-window-width
                                             (window-body-width window))))
                               (unless (zerop delta)
                                 (ignore-errors (window-resize window delta t)))))))
                   `((window-height . ,herdr-window-height)))
               (window-parameters . ((no-delete-other-windows . t))))))
           (window (display-buffer buffer)))
      (when window (select-window window))
      window))))

(defvar herdr-appearance-retry-delay 10
  "Seconds after an attach to tell an agent herdr had not yet detected.")

(defvar-local herdr-terminal-id nil
  "Id of the herdr terminal this buffer shows.")
(put 'herdr-terminal-id 'permanent-local t)

(defvar-local herdr-terminal-server-key nil
  "Canonical server key of the herdr terminal this buffer shows.")
(put 'herdr-terminal-server-key 'permanent-local t)

(defvar-local herdr--buffer-name nil
  "The name herdr gave this terminal buffer, while it answers to it.")
(put 'herdr--buffer-name 'permanent-local t)

(defvar-local herdr--terminal-closing nil
  "Non-nil while deliberately closing this terminal attachment.")

(defvar-local herdr--terminal-error-reported nil
  "Non-nil after this attachment's CLI error has been reported.")

(defun herdr--terminal-closing ()
  "Suppress exit diagnostics during deliberate buffer cleanup."
  (setq herdr--terminal-closing t))

(defun herdr--watch-ghostel-exit ()
  "Capture Herdr errors before Ghostel deletes this terminal buffer."
  (when herdr-terminal-id
    (add-hook 'ghostel-exit-functions #'herdr--terminal-exited -90 t)
    (add-hook 'kill-buffer-hook #'herdr--terminal-closing -90 t)))

(defcustom herdr-terminal-quiet-exit-regexps
  '("\\`detached from "
    "\\`server shut down: terminal [^ ]+ exited\\'")
  "Regexps matching the CLI lines that end a terminal without a fault.
An attachment ends when the terminal it shows does, and the process
there ending - an agent given \\[universal-argument] \\`C-d', a shell
told to exit - is the terminal running its course rather than anything
going wrong.  A line matching none of these is reported."
  :type '(repeat regexp)
  :group 'herdr)

(defun herdr--terminal-quiet-exit-p (line)
  "Return non-nil when LINE ends a terminal without a fault."
  (seq-some (lambda (regexp) (string-match-p regexp line))
            herdr-terminal-quiet-exit-regexps))

(defun herdr--terminal-error-reason (text)
  "Return the last Herdr CLI error line in TEXT, or nil."
  (save-match-data
    (let ((start 0)
          (case-fold-search nil)
          reason)
      (while (string-match "^herdr: \\([^\n]+\\)" text start)
        (setq start (match-end 0))
        (let ((line (string-trim (match-string 1 text))))
          (setq reason (unless (herdr--terminal-quiet-exit-p line) line))))
      reason)))

(defvar herdr-terminal-exit-functions nil
  "Functions called when an attached terminal ends on its own.
Each is called with the terminal buffer and the process event that
ended it, while the buffer is still live.  A terminal Emacs closes
itself ends under `herdr--terminal-closing' and does not call them.")

(defun herdr--terminal-exit-event (buffer event)
  "Announce EVENT ending a terminal in BUFFER, unless it was closed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless herdr--terminal-closing
        (run-hook-with-args 'herdr-terminal-exit-functions buffer event)))))

(defun herdr--watch-terminal-exit (buffer)
  "Announce the process showing BUFFER ending.
The announcement comes before the backend's sentinel runs, which may
delete the buffer.  A later wrapper keeps this one in its chain by
calling the sentinel already in place."
  (when-let* ((process (get-buffer-process buffer))
              ((process-live-p process))
              ((not (process-get process 'herdr--terminal-exit-watched))))
    (process-put process 'herdr--terminal-exit-watched t)
    (let ((sentinel (process-sentinel process)))
      (process-put process 'herdr--terminal-exit-sentinel sentinel)
      (set-process-sentinel
       process
       (lambda (process event)
         (unless (process-live-p process)
           (herdr--terminal-exit-event buffer event))
         (when sentinel
           (funcall sentinel process event)))))))

(defun herdr--terminal-exited (buffer _event)
  "Retain BUFFER's Herdr CLI error before backend exit cleanup."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (or herdr--terminal-closing herdr--terminal-error-reported)
        (let* ((output (or (and (bound-and-true-p ghostel--term)
                                (fboundp 'ghostel--copy-all-text)
                                (ghostel--copy-all-text ghostel--term))
                           (buffer-substring-no-properties (point-min) (point-max))))
               (text (substring output (max 0 (- (length output) 16384))))
               (reason (herdr--terminal-error-reason text)))
          (when reason
            (setq herdr--terminal-error-reported t)
            (let ((summary (format "herdr %s: %s" herdr-terminal-id reason))
                  (socket herdr-terminal-server-key)
                  (diagnostics (get-buffer-create "*herdr-errors*")))
              (with-current-buffer diagnostics
                (unless (derived-mode-p 'special-mode) (special-mode))
                (let ((inhibit-read-only t))
                  (goto-char (point-max))
                  (insert (format "%s\n%s\nSocket: %s\n\n%s\n\n"
                                  (format-time-string "%FT%T%z") summary socket text))))
              (display-warning 'herdr
                               (format "%s; output retained in %s"
                                       summary (buffer-name diagnostics))
                               :error))))))))

(defcustom herdr-report-focus-loss nil
  "Whether attached terminals report Emacs focus loss to their process.
Herdr's own client also reports focus for the terminal, but only speaks
again when its focus changes, so a focus-out from Emacs leaves the
process believing nobody is looking.  Nil drops the focus-out: Emacs
reports focus-in only, and the process otherwise follows herdr."
  :type 'boolean
  :group 'herdr)

(defvar ghostel--focus-state)

(defun herdr--ghostel-focus-event (function term gained)
  "Call FUNCTION with TERM and GAINED unless it reports focus loss to herdr.
Resets `ghostel--focus-state' for a dropped focus-out so the next
focus-in still goes through."
  (if (or gained herdr-report-focus-loss (not herdr-terminal-id))
      (funcall function term gained)
    (setq ghostel--focus-state nil)
    nil))

(advice-add 'ghostel--focus-event :around #'herdr--ghostel-focus-event)

(defcustom herdr-pinned-agents '("claude")
  "Agents whose attachment never scrolls past the terminal's last row.
These agents redraw their screen as a TUI does, so the space below it
holds nothing, and every redraw would snap an overscrolled window back."
  :type '(repeat string)
  :group 'herdr)

(declare-function ghostel--pixel-anchor "ext:ghostel" (window target))
(declare-function ghostel--set-window-vscroll "ext:ghostel"
                  (window vscroll &optional pixels-p preserve-vscroll-p))

(defun herdr--bottom-anchor (window)
  "Return (START VSCROLL) placing the last row at WINDOW's bottom."
  (if (display-graphic-p (window-frame window))
      (ghostel--pixel-anchor window (point-max))
    (with-selected-window window
      (save-excursion
        (goto-char (point-max))
        (forward-line (- (if (bolp) 0 1) (floor (window-screen-lines))))
        (list (point) 0)))))

(defun herdr--fills-window-p (window start)
  "Return non-nil when the rows from START reach WINDOW's bottom.
Every row is at least a default line tall, so enough of them prove it
without the pixel-exact anchor, a window anchored there included."
  (save-excursion
    (goto-char start)
    (zerop (forward-line (ceiling (+ (window-body-height window t)
                                     (window-vscroll window t))
                                  (window-default-line-height window))))))

(defun herdr--pin-key (window start)
  "Return what WINDOW's bottom anchor depends on with START at its top.
Output that rewrites a row in place, as typing and a spinner do, leaves
it unchanged."
  (list start (window-vscroll window t) (count-lines start (point-max))
        (window-body-height window t) (window-body-width window t)))

(defun herdr--pin-bottom (window start)
  "Scroll WINDOW back when START shows space below the terminal's last row.
The anchor is measured again only once the rows it was measured on
changed."
  (with-current-buffer (window-buffer window)
    (when-let* (((derived-mode-p 'ghostel-mode))
                ((not (herdr--fills-window-p window start)))
                ((not (equal (window-parameter window 'herdr--pinned)
                             (herdr--pin-key window start)))))
      (let ((anchor (herdr--bottom-anchor window)))
        (when (and anchor
                   (or (> start (car anchor))
                       (and (= start (car anchor))
                            (> (window-vscroll window t) (nth 1 anchor)))))
          (set-window-start window (car anchor) t)
          (ghostel--set-window-vscroll window (nth 1 anchor) t t))
        (set-window-parameter window 'herdr--pinned
                              (herdr--pin-key window (window-start window)))))))

(defun herdr--terminal-agent (terminal-id)
  "Return the agent herdr runs in TERMINAL-ID, or nil."
  (condition-case nil
      (alist-get 'agent (seq-find (lambda (agent)
                                    (equal (alist-get 'terminal_id agent) terminal-id))
                                  (herdr-agents)))
    (herdr-error nil)))

(defvar herdr-pin-bottom-mode)

(defun herdr--ultra-scroll-down (function delta)
  "Call FUNCTION with DELTA, stopping at the last row in a pinned buffer.
Clamping before redisplay keeps the overscroll from ever showing, and
the last row ends the scroll where `ultra-scroll' would jump to the
buffer's end."
  (if (not herdr-pin-bottom-mode)
      (funcall function delta)
    (unwind-protect
        (ignore-error end-of-buffer
          (funcall function delta))
      (herdr--pin-bottom (selected-window) (window-start)))))

(advice-add 'ultra-scroll-down :around #'herdr--ultra-scroll-down)

(define-minor-mode herdr-pin-bottom-mode
  "Keep this terminal's window from scrolling past its last row.
An attachment of one of `herdr-pinned-agents' starts with it on."
  :lighter nil
  (if herdr-pin-bottom-mode
      (add-hook 'window-scroll-functions #'herdr--pin-bottom nil t)
    (remove-hook 'window-scroll-functions #'herdr--pin-bottom t)))

(defcustom herdr-drawn-cursor-agents '("claude")
  "Agents whose attachment hides the cursor they paint into the screen.
These agents draw their cursor as an inverse cell, which covers the
cursor Emacs draws for the buffer's state."
  :type '(repeat string)
  :group 'herdr)

(defvar ghostel--cursor-char-pos)

(defvar-local herdr--cursor-cell nil
  "Overlay clearing the inverse cell under the terminal's cursor.")

(defun herdr--hide-drawn-cursor (buffer &rest _)
  "Clear the inverse cell under BUFFER's terminal cursor.
Runs after each redraw of BUFFER while `herdr-hide-drawn-cursor-mode'
is on there."
  (when (and (buffer-live-p buffer)
             (buffer-local-value 'herdr-hide-drawn-cursor-mode buffer))
    (with-current-buffer buffer
      (let ((pos (bound-and-true-p ghostel--cursor-char-pos)))
        (if (and pos (< pos (point-max)))
            (if (overlayp herdr--cursor-cell)
                (move-overlay herdr--cursor-cell pos (1+ pos))
              (setq herdr--cursor-cell (make-overlay pos (1+ pos) nil t))
              (overlay-put herdr--cursor-cell 'face '(:inverse-video nil)))
          (when (overlayp herdr--cursor-cell)
            (delete-overlay herdr--cursor-cell)))))))

(advice-add 'ghostel--redraw-now :after #'herdr--hide-drawn-cursor)

(declare-function ghostel--anchor-window "ext:ghostel" (&optional window force following))

(defun herdr--following-p (window)
  "Return non-nil when WINDOW shows the terminal's last row.
The rows from its start reach `point-max' within its height and a row of
slack, as a window anchored there leaves for a partial top row."
  (save-excursion
    (goto-char (window-start window))
    (not (zerop (forward-line (+ 2 (ceiling (+ (window-body-height window t)
                                               (window-vscroll window t))
                                            (window-default-line-height window))))))))

(defun herdr--pin-around-redraw (redraw buffer &rest args)
  "Call REDRAW with BUFFER and ARGS, keeping pinned windows at its last row.
A redraw that ends the rows above a window's bottom without moving its
start runs no `window-scroll-functions', so the pin is redone here.  A
window that showed the last row before the redraw and is left behind it
after is anchored again: ghostel leaves a window it took to be scrolled
past the last row where it is, and stops following once output has
grown under it.  A window scrolled up into history was not following
and stays where it is."
  (if (not (and (buffer-live-p buffer)
                (buffer-local-value 'herdr-pin-bottom-mode buffer)))
      (apply redraw buffer args)
    (let ((following (with-current-buffer buffer
                       (seq-filter #'herdr--following-p
                                   (get-buffer-window-list buffer nil t)))))
      (prog1 (apply redraw buffer args)
        (when (buffer-live-p buffer)
          (with-current-buffer buffer
            (dolist (window (get-buffer-window-list buffer nil t))
              (if (and (memq window following)
                       (not (herdr--following-p window)))
                  (ghostel--anchor-window window nil t)
                (herdr--pin-bottom window (window-start window))))))))))

(advice-add 'ghostel--redraw-now :around #'herdr--pin-around-redraw)

(defvar ghostel-ignore-cursor-change)
(declare-function evil-refresh-cursor "ext:evil-common" (&optional state buffer))

(define-minor-mode herdr-hide-drawn-cursor-mode
  "Hide the cursor this terminal's agent paints as an inverse cell.
The agent hides the terminal's own cursor too, so the terminal's cursor
requests are ignored and the cursor is the one the buffer's state asks
for: a terminal herdr rebuilt shows its cursor, and the agent does not
hide it again.  An attachment of one of `herdr-drawn-cursor-agents'
starts with it on."
  :lighter nil
  (cond
   (herdr-hide-drawn-cursor-mode
    (setq-local ghostel-ignore-cursor-change t)
    (setq cursor-type (default-value 'cursor-type))
    (when (fboundp 'evil-refresh-cursor)
      (evil-refresh-cursor))
    (herdr--hide-drawn-cursor (current-buffer)))
   (t
    (kill-local-variable 'ghostel-ignore-cursor-change)
    (when (overlayp herdr--cursor-cell)
      (delete-overlay herdr--cursor-cell)
      (setq herdr--cursor-cell nil)))))

(defun herdr--agent-modes (buffer agent)
  "Turn on in BUFFER the modes AGENT's attachment starts with.
See `herdr-pinned-agents' and `herdr-drawn-cursor-agents'."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (member agent herdr-pinned-agents)
        (herdr-pin-bottom-mode))
      (when (member agent herdr-drawn-cursor-agents)
        (herdr-hide-drawn-cursor-mode)))))

(defvar herdr-buffer-functions nil
  "Functions called with each buffer that starts showing a herdr terminal.
Runs for plain attachments and for the buffers other integrations build
around a terminal, so an environment can claim the buffer - pinning it
to a workspace, say - in one place.")

(defun herdr-claim-buffer (buffer terminal-id &optional agent)
  "Mark BUFFER as showing TERMINAL-ID on the server in scope.
AGENT names what runs there, asked of herdr when nil; see
`herdr-pinned-agents'.  `herdr-buffer-functions' then sees the buffer."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq herdr-terminal-id terminal-id
            herdr-terminal-server-key (herdr-server-key)))
    (when (or herdr-pinned-agents herdr-drawn-cursor-agents)
      (herdr--agent-modes buffer (or agent (herdr--terminal-agent terminal-id))))
    (herdr--watch-terminal-exit buffer)
    (run-hook-with-args 'herdr-buffer-functions buffer)
    buffer))

(defvar herdr--terminal-buffer-index nil
  "Live terminal buffers by (TERMINAL-ID . SERVER-KEY), or nil to search.
Bound by `herdr-with-terminal-buffer-index'.")

(defmacro herdr-with-terminal-buffer-index (&rest body)
  "Run BODY looking terminal buffers up in one index of the live ones.
BODY must not create or kill terminal buffers."
  (declare (indent 0) (debug t))
  `(let ((herdr--terminal-buffer-index
          (or herdr--terminal-buffer-index
              (let ((index (make-hash-table :test #'equal)))
                (dolist (buffer (reverse (buffer-list)) index)
                  (when-let* ((id (buffer-local-value 'herdr-terminal-id buffer))
                              ((get-buffer-process buffer)))
                    (puthash (cons id (buffer-local-value
                                       'herdr-terminal-server-key buffer))
                             buffer index)))))))
     ,@body))

(defun herdr-terminal-buffer (terminal-id &optional server-key)
  "Return the live buffer showing TERMINAL-ID on SERVER-KEY, if there is one."
  (when terminal-id
    (let ((server-key (or server-key (herdr-server-key))))
      (if herdr--terminal-buffer-index
          (gethash (cons terminal-id server-key) herdr--terminal-buffer-index)
        (cl-find-if (lambda (buffer)
                      (and (equal (buffer-local-value 'herdr-terminal-id buffer) terminal-id)
                           (equal (buffer-local-value 'herdr-terminal-server-key buffer)
                                  server-key)
                           (get-buffer-process buffer)))
                    (buffer-list))))))

(defun herdr--free-buffer-name (label terminal-id &optional server-key directory
                                      agent)
  "Return a buffer name for LABEL that no other terminal answers to.
SERVER-KEY identifies the server terminal identity belongs to,
DIRECTORY is where the terminal TERMINAL-ID works and AGENT what runs
there.  A taken name gets a counter.  Signals when TERMINAL-ID is the
one already there."
  (let* ((base (funcall herdr-buffer-name-function label directory terminal-id agent))
         (name base)
         (server-key (or server-key (herdr-server-key)))
         (counter 1))
    (while (when-let* ((buffer (get-buffer name))
                       ((get-buffer-process buffer)))
             (when (and (equal (buffer-local-value 'herdr-terminal-id buffer) terminal-id)
                        (equal (buffer-local-value 'herdr-terminal-server-key buffer)
                               server-key))
               (user-error "Buffer %s is already attached" name))
             (setq name (if (string-suffix-p "*" base)
                            (format "%s<%d>*" (substring base 0 -1) (cl-incf counter))
                          (format "%s<%d>" base (cl-incf counter))))))
    name))

(defun herdr-live-directory (directory)
  "Return DIRECTORY as a directory name Emacs can work in, or nil.
A terminal keeps reporting where its process sits even once nothing answers
for it - a worktree removed, a checkout trashed - and a buffer holding
one as its `default-directory' takes down everything that consults it,
from the mode hooks that run on attach to every later command."
  (when (and (stringp directory)
             (not (string-empty-p directory))
             (file-accessible-directory-p directory))
    (file-name-as-directory (expand-file-name directory))))

(cl-defun herdr-attach-terminal (terminal-id &key label directory
                                             (takeover herdr-attach-takeover)
                                             display agent)
  "Attach TERMINAL-ID to an Emacs terminal buffer.
LABEL and AGENT name the buffer, DIRECTORY sets its `default-directory'
when one still answers for it, TAKEOVER claims input ownership, and
DISPLAY shows the buffer when non-nil.  AGENT names what runs there, as
`herdr-claim-buffer' takes it.  Returns the buffer."
  (let* ((server (herdr-server-key))
         (name (herdr--free-buffer-name (or label terminal-id) terminal-id
                                        server directory agent)))
    (when-let* ((existing (get-buffer name)))
      (kill-buffer existing))
    (let ((buffer (get-buffer-create name))
          (command (herdr-attach-command terminal-id (not takeover))))
      (with-current-buffer buffer
        (setq herdr-terminal-id terminal-id
              herdr-terminal-server-key server)
        (if-let* ((live (herdr-live-directory directory)))
            (setq default-directory live)
          (when directory
            (message "herdr: %s works in %s, which is gone"
                     (or label terminal-id)
                     (abbreviate-file-name directory)))))
      (let ((process-environment (herdr-process-environment)))
        (setq buffer (herdr--terminal-exec buffer (car command) (cdr command))))
      (with-current-buffer buffer
        (setq herdr--buffer-name (buffer-name)))
      (herdr-claim-buffer buffer terminal-id agent)
      (when display (herdr-display-buffer buffer))
      (run-with-timer herdr-appearance-retry-delay nil #'herdr-tell-appearance)
      buffer)))

;;;; Telling agents the appearance

(defcustom herdr-appearance-agents '("claude")
  "Agents an attached terminal tells whether Emacs is light or dark.
Herdr passes a terminal the color scheme its own clients report,
and an attachment reports none, so Emacs reports its own to these
agents, as a terminal does when its color scheme changes."
  :type '(repeat string)
  :group 'herdr)

(defvar-local herdr--appearance nil
  "Appearance this attachment's agent was last told, `light' or `dark'.")
(put 'herdr--appearance 'permanent-local t)

(defun herdr--appearance ()
  "Return `dark' or `light' after the default face's background, or nil."
  (when-let* ((rgb (color-name-to-rgb (face-background 'default nil t))))
    (if (color-dark-p rgb) 'dark 'light)))

(defun herdr--appearance-pending (appearance)
  "Return the live attachments whose agent was not told APPEARANCE."
  (seq-filter (lambda (buffer)
                (and (buffer-local-value 'herdr-terminal-id buffer)
                     (not (eq (buffer-local-value 'herdr--appearance buffer)
                              appearance))
                     (process-live-p (get-buffer-process buffer))))
              (buffer-list)))

(defun herdr-tell-appearance (&rest _)
  "Tell each attached agent of `herdr-appearance-agents' Emacs's appearance.
The report is the one a terminal sends an application that asked to
hear of color scheme changes: CSI ? 997 ; 1 n for dark, 2 for light."
  (when-let* ((appearance (herdr--appearance))
              (buffers (herdr--appearance-pending appearance)))
    (let ((agents (condition-case nil (herdr-agents) (herdr-error nil))))
      (dolist (buffer buffers)
        (let* ((terminal-id (buffer-local-value 'herdr-terminal-id buffer))
               (agent (seq-find (lambda (agent)
                                  (equal (alist-get 'terminal_id agent) terminal-id))
                                agents)))
          (when (member (alist-get 'agent agent) herdr-appearance-agents)
            (with-current-buffer buffer
              (setq herdr--appearance appearance)
              (herdr-terminal-send
               (if (eq appearance 'dark) "\e[?997;1n" "\e[?997;2n")))))))))

(add-hook 'enable-theme-functions #'herdr-tell-appearance)

;;;; Completion

(defun herdr-follow-labels (entries)
  "Rename the terminal buffers ENTRIES show after the labels they go by now.
An agent's label moves when it titles its conversation or sheds the
placeholder name it launched under; its buffer keeps the name herdr gave
it until then.  A buffer renamed by hand is left as it is."
  (dolist (entry entries)
    (let ((directory (herdr-entry-directory entry))
          (agent (alist-get 'agent entry)))
      (when-let* ((target (herdr--entry-target entry))
                  (buffer (herdr-terminal-buffer (cdr target) (car target)))
                  (given (buffer-local-value 'herdr--buffer-name buffer))
                  ((equal (buffer-name buffer) given))
                  (label (herdr--entry-label entry))
                  ((not (equal (funcall herdr-buffer-name-function
                                        label directory (cdr target) agent)
                               given)))
                  (name (ignore-error user-error
                          (herdr--free-buffer-name label (cdr target) (car target)
                                                   directory agent))))
        (with-current-buffer buffer
          (rename-buffer name)
          (setq herdr--buffer-name name))))))

(defun herdr-entry-label (entry)
  "Return the name ENTRY is known by, for whatever reads herdr's entries.
`herdr-entry-directory' answers for the other half of an entry a package
outside herdr wants: what it is called and where it runs."
  (herdr--entry-label entry))

(defcustom herdr-entry-label-decorations
  '("\\`π[[:space:]]*\\(?:[>!∴:/|\\-]\\|[\u2800-\u28ff]\\|[\U0001F311-\U0001F318]\\)[[:space:]]+")
  "Regexps whose match is taken off the front of an entry's label.
A harness writes what it likes into its terminal's title, and herdr
answers with the title as it found it.  Oh My Pi leads with its own mark
and a glyph saying whose turn it is, which says nothing the dashboard's
own columns do not; a regexp here takes such a preamble off.

A pattern is held to the whole preamble - the mark and the glyph behind
it - so a title that merely begins with the same character keeps every
word of it.  One that would leave nothing behind is ignored, and one
that cannot be read as a regexp is passed over rather than taking the
label with it."
  :type '(repeat regexp)
  :group 'herdr)

(defun herdr--undecorated-label (label)
  "Return LABEL without the preamble its harness wrote in front of it.
LABEL is answered unchanged unless a pattern matches its very front and
leaves something behind."
  (if (not (stringp label))
      label
    (or (seq-some
         (lambda (pattern)
           (condition-case nil
               (when (and (string-match pattern label) (zerop (match-beginning 0)))
                 (let ((rest (string-trim (substring label (match-end 0)))))
                   (and (not (string-empty-p rest)) rest)))
             (error nil)))
         herdr-entry-label-decorations)
        label)))

(declare-function herdr-agent-name-slug "herdr-agent" (string))
(declare-function herdr-agent-keep-names "herdr-agent" (entries))

(defcustom herdr-agent-title-function #'identity
  "Function turning an agent's herdr name into the title it is shown by.
The name stays what herdr knows the agent by and what a target or a herd
addresses it with; only what is displayed changes."
  :type 'function
  :group 'herdr)

(defun herdr-agent-title (name)
  "Return the title `herdr-agent-title-function' shows agent NAME by."
  (and name (funcall herdr-agent-title-function name)))

(defun herdr-agent-entry-title (entry)
  "Return the title agent ENTRY is shown by, or nil where it has no name.
That is the title its name was given as, kept in its terminal's `title'
label, while the name is still that title's slug; otherwise what
`herdr-agent-title-function' makes of the name."
  (when-let* ((name (alist-get 'name entry)))
    (let ((title (alist-get 'title (alist-get 'tokens entry))))
      (if (and (stringp title) (not (string-empty-p title))
               (fboundp 'herdr-agent-name-slug)
               (equal (herdr-agent-name-slug title) name))
          title
        (herdr-agent-title name)))))

(defun herdr--terminal-label (entry)
  "Return the label ENTRY's terminal title makes.
An agent's title that is already a name, as a harness naming its session
leaves it, is shown by `herdr-agent-title-function' as a name would be."
  (let ((label (herdr--undecorated-label
                (alist-get 'terminal_title_stripped entry))))
    (if (and (stringp label) (alist-get 'agent entry)
             (fboundp 'herdr-agent-name-slug)
             (equal (herdr-agent-name-slug label) label))
        (herdr-agent-title label)
      label)))

(defun herdr--entry-label (entry)
  "Return a short label for terminal or agent ENTRY."
  (or (herdr-agent-entry-title entry)
      (alist-get 'label entry)
      (herdr--terminal-label entry)
      (alist-get 'agent entry)
      (alist-get 'terminal_id entry)))

(defun herdr-entry-directory (entry)
  "Return the directory terminal or agent ENTRY is working in.
Herdr reports both where the terminal was opened and where its foreground
process actually sits, and an agent that moves itself — into a worktree,
say — only moves the latter."
  (let ((foreground (alist-get 'foreground_cwd entry))
        (start (alist-get 'cwd entry)))
    (cond ((and (stringp foreground) (not (string-empty-p foreground)))
           foreground)
          ((and (stringp start) (not (string-empty-p start))) start))))

(defvar herdr-entry-annotation-functions nil
  "Functions adding annotation fields to a terminal entry.
Each is called with the entry and returns a string to append to the
completion annotation, or nil.")

(defun herdr--entry-buffer (entry)
  "Return the live buffer showing ENTRY, if any."
  (let ((buffer (alist-get 'buffer entry)))
    (if (buffer-live-p buffer)
        buffer
      (herdr-terminal-buffer (alist-get 'terminal_id entry)
                             (alist-get 'server_key entry)))))

(defun herdr--entry-key (entry)
  "Return the identity ENTRY is deduplicated by."
  (cons (or (alist-get 'server_key entry) (herdr-server-key))
        (or (alist-get 'terminal_id entry)
            (herdr--entry-label entry))))

(defun herdr--entry-annotation (entry)
  "Return the completion annotation for terminal or agent ENTRY."
  (string-join
   (delq nil (append (list (alist-get 'terminal_id entry)
                           (alist-get 'agent entry)
                           (alist-get 'agent_status entry)
                           (when-let* ((cwd (herdr-entry-directory entry)))
                             (abbreviate-file-name cwd)))
                     (mapcar (lambda (fn) (funcall fn entry))
                             herdr-entry-annotation-functions)))
   "  "))

(defun herdr--candidates (entries)
  "Return an alist of completion candidates for ENTRIES."
  (let ((candidates nil))
    (dolist (entry entries (nreverse candidates))
      (let ((candidate (herdr--entry-label entry)))
        (when (assoc candidate candidates)
          (setq candidate (format "%s (%s)" candidate (herdr--entry-key entry))))
        (push (cons candidate entry) candidates)))))

(cl-defun herdr-read-entry (prompt entries &key require-agent affixation (group t))
  "Read one of ENTRIES with PROMPT and return its alist.
REQUIRE-AGENT keeps only entries running that agent kind.
AFFIXATION draws one entry, standing in for the annotation: it is called
with a candidate and its entry and answers with the name to show and
what goes before and after it.  A shortened name is only what the row
shows, so the whole of it still matches.  GROUP nil offers the entries
flat, which is what a list of one kind wants; a function is called with
an entry and answers with the heading it goes under."
  (let* ((entries (if require-agent
                      (cl-remove-if-not
                       (lambda (entry) (equal (alist-get 'agent entry) require-agent))
                       entries)
                    entries))
         (candidates (herdr--candidates entries))
         (metadata
          (append
           (if affixation
               `((affixation-function
                  . ,(lambda (choices)
                       (mapcar
                        (lambda (choice)
                          (if-let* ((entry (cdr (assoc choice candidates))))
                              (funcall affixation choice entry)
                            (list choice "" "")))
                        choices))))
             `((annotation-function
                . ,(lambda (candidate)
                     (when-let* ((entry (cdr (assoc candidate candidates))))
                       (concat "   " (herdr--entry-annotation entry)))))))
           (when group
             `((group-function
                . ,(lambda (candidate transform)
                     (if transform
                         candidate
                       (when-let* ((entry (cdr (assoc candidate candidates))))
                         (if (functionp group)
                             (funcall group entry)
                           (or (alist-get 'kind entry) "herdr"))))))))
           '((display-sort-function . identity)
             (cycle-sort-function . identity)
             (category . herdr-entry)))))
    (unless candidates
      (user-error "No matching herdr %s" (or require-agent "terminal")))
    (let ((choice (completing-read
                   prompt
                   (lambda (string predicate action)
                     (if (eq action 'metadata)
                         (cons 'metadata metadata)
                       (complete-with-action action candidates string predicate)))
                   nil t)))
      (cdr (assoc choice candidates)))))

(declare-function herdr-status--read-agent-affixation "herdr-status" (entries))
(declare-function herdr-status-switch-agents "herdr-status" ())

(defun herdr-read-agent (prompt &optional entries local)
  "Read one of the running agents with PROMPT and return its entry.
ENTRIES defaults to the agents in scope, which inside a dashboard are
the ones it shows.  Every command that picks an agent reads it here, so
they all offer the same rows: the state, the name, and the harness,
branch and working directory behind it, drawn in the dashboard's own
faces.  A name too long for `herdr-read-agent-name-width' is cut short
in the row alone and still matches in full.  The agent reached for most
recently leads, so the one meant is usually the one already under the
cursor.  The members of LOCAL lead under a workspace heading and the
rest follow under a global one.  Without the dashboard installed the
plain annotation stands in."
  (let* ((dashboard (require 'herdr-status nil t))
         (entries (herdr-recent-first
                   (or entries (if dashboard
                                   (herdr-status-switch-agents)
                                 (herdr-entries-in-scope)))))
         (local (seq-filter (lambda (entry) (memq entry local)) entries))
         (entries (if local
                      (append local (seq-remove (lambda (entry) (memq entry local))
                                                entries))
                    entries))
         (group (and local
                     (lambda (entry)
                       (if (memq entry local) "Workspace" "Global")))))
    (if dashboard
        (herdr-read-entry prompt entries
                          :affixation (herdr-status--read-agent-affixation entries)
                          :group group)
      (herdr-read-entry prompt entries :group group))))

;;;; Entries

(defvar herdr-session-functions '(herdr-agent-sessions)
  "Functions returning lists of entries for `herdr-jump'.
Entries are alists; `kind' names the group they appear under and
`buffer' points at the Emacs buffer showing them, when one exists.")

(defvar herdr--keep-names t
  "Non-nil when `herdr-agent-sessions' keeps the names its agents go by.")

(defvar herdr--session-read-functions nil
  "Functions called with nil and ERROR once the core has been read.
ERROR is nil when the core answered, and the error it failed with when
`herdr--session-entries' got nothing from it.")

(defvar herdr-entries-in-scope-function #'herdr-sessions
  "Function answering with the entries a command reads a target from.
A dashboard binds this to the entries it shows, so a command reading a
target offers what is on screen - the workspace or project it is scoped
to, and what its filters left - rather than every terminal the core
reports.")

(defun herdr-entries-in-scope ()
  "Return the entries a command should read a target from."
  (funcall herdr-entries-in-scope-function))

(defun herdr-agent-sessions ()
  "Return the agents the core runs as entries."
  (let ((entries (mapcar (lambda (agent)
                           (append `((kind . "herdr")
                                     (server_key . ,(herdr-server-key)))
                                   agent))
                         (herdr-agents))))
    (if (and herdr--keep-names (fboundp 'herdr-agent-keep-names))
        (herdr-agent-keep-names entries)
      entries)))

(defun herdr--session-entries ()
  "Return the entries every function of `herdr-session-functions' answers.
A core that cannot be read answers none, and
`herdr--session-read-functions' learn how the read went."
  (condition-case error
      (let ((entries (apply #'append (mapcar #'funcall herdr-session-functions)))
            (server (herdr-server-key)))
        (run-hook-with-args 'herdr--session-read-functions nil nil)
        (mapcar (lambda (entry)
                  (let ((entry (copy-alist entry)))
                    (unless (alist-get 'server_key entry)
                      (setf (alist-get 'server_key entry) server))
                    entry))
                entries))
    (herdr-error
     (run-hook-with-args 'herdr--session-read-functions nil error)
     nil)))

(defun herdr-sessions ()
  "Return every running terminal entry, one per terminal.
Entries that already have an Emacs buffer win over bare ones."
  (let ((seen (make-hash-table :test 'equal))
        (order nil))
    (dolist (entry (herdr--session-entries))
      (let* ((key (herdr--entry-key entry))
             (previous (gethash key seen)))
        (cond
         ((null previous)
          (puthash key entry seen)
          (push key order))
         ((and (herdr--entry-buffer entry) (not (herdr--entry-buffer previous)))
          (puthash key entry seen)))))
    (mapcar (lambda (key) (gethash key seen)) (nreverse order))))

(defvar herdr--recent-session-targets nil
  "Session targets ordered from most to least recently used.")

(defun herdr--entry-server (entry)
  "Return the canonical server key ENTRY belongs to."
  (or (alist-get 'server_key entry) (herdr-server-key)))

(defun herdr--entry-target (entry)
  "Return ENTRY's composite server and terminal target, or nil."
  (when-let* ((server-key (alist-get 'server_key entry))
              (terminal-id (alist-get 'terminal_id entry)))
    (cons server-key terminal-id)))

(defvar herdr-foreground-functions nil
  "Functions called with the target of an agent that came to the foreground.")

(defun herdr--record-session-target (target)
  "Move composite TARGET to the front of the recent list."
  (when (and target (not (equal target (car herdr--recent-session-targets))))
    (setq herdr--recent-session-targets
          (cons target (delete target herdr--recent-session-targets)))
    (run-hook-with-args 'herdr-foreground-functions target))
  target)

(defun herdr-recent-first (entries)
  "Return ENTRIES with the ones reached for most recently leading.
What is left keeps the order it came in, so a dashboard's own sort still
decides among the agents nothing has been near."
  (let ((recent (delq nil
                      (mapcar (lambda (target)
                                (cl-find target entries
                                         :key #'herdr--entry-target :test #'equal))
                              herdr--recent-session-targets))))
    (append recent (cl-remove-if (lambda (entry) (memq entry recent)) entries))))

(defun herdr--prune-session-targets (entries)
  "Drop recent targets that are absent from ENTRIES."
  (let ((targets (delq nil (mapcar #'herdr--entry-target entries))))
    (setq herdr--recent-session-targets
          (cl-remove-if-not (lambda (target) (member target targets))
                            herdr--recent-session-targets))))

(defun herdr-visit (entry)
  "Show ENTRY and return its buffer.
An entry that nothing shows yet is attached first."
  (let ((buffer
         (if-let* ((buffer (herdr--entry-buffer entry)))
             (progn (pop-to-buffer buffer) buffer)
           (herdr-attach-entry entry))))
    (when (and buffer (alist-get 'agent entry))
      (herdr--record-session-target (herdr--entry-target entry)))
    buffer))

;;;; Commands

(autoload 'herdr-agent-attach-entry "herdr-agent")
(defvar herdr-attach-functions '(herdr-agent-attach-entry)
  "Functions that may claim an entry before it is attached as a terminal.
Each is called with the terminal or agent entry and returns the buffer it
opened, or nil to let the next one try.  The plain terminal attach runs
only when all of them decline.")

(defun herdr-attach-entry (entry)
  "Attach ENTRY and return the buffer showing it.
Gives `herdr-attach-functions' the first chance to claim ENTRY."
  (let ((entry (copy-tree entry)))
    (setf (alist-get 'server_key entry) (herdr-server-key))
    (or (run-hook-with-args-until-success 'herdr-attach-functions entry)
        (herdr-attach-terminal (alist-get 'terminal_id entry)
                               :label (herdr--entry-label entry)
                               :directory (herdr-entry-directory entry)
                               :takeover herdr-attach-takeover
                               :display t
                               :agent (alist-get 'agent entry)))))

;;;###autoload
(defun herdr-attach-agent (agent)
  "Attach the terminal of herdr AGENT to an Emacs buffer.
Offers the core's agents, read the way every other agent prompt reads
them."
  (interactive (list (herdr-read-agent "Attach herdr agent: "
                                       (herdr-agent-sessions))))
  (herdr-attach-entry agent))

;;;###autoload
(defun herdr-attach-plain-terminal (terminal)
  "Attach herdr-core TERMINAL, one running no agent, to an Emacs buffer.
Offers the core's terminals that run no agent, which
`herdr-attach-agent' already offers and draws far better than a plain
row can."
  (interactive
   (list (let ((terminals (mapcar #'herdr--terminal-entry
                                  (cl-remove-if #'herdr--terminal-agent-p
                                                (herdr-terminals)))))
           (unless terminals
             (user-error "Every terminal runs an agent; attach one of those"))
           (herdr-read-entry
            "Attach herdr terminal: "
            (mapcar (lambda (entry) (cons '(kind . "herdr") entry)) terminals)))))
  (herdr-attach-entry terminal))

;;;###autoload
(defun herdr-jump (entry)
  "Jump to a running terminal ENTRY, whether or not Emacs already shows it."
  (interactive (list (herdr-read-entry "Jump to: " (herdr-sessions))))
  (herdr-visit entry))

(provide 'herdr)
;;; herdr.el ends here
