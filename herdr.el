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

;; Herdr runs a persistent server that owns terminals and exposes a
;; newline-delimited JSON socket API.  This package speaks that API and
;; attaches server-owned terminals into Emacs terminal buffers, so a herdr
;; pane and an Emacs buffer are two views of one process.
;;
;;   M-x herdr-attach-agent   attach a running agent's terminal
;;   M-x herdr-attach-pane    attach any pane's terminal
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
  "Whether attaching claims input ownership of the terminal.
Only one writable direct-attach client owns input per terminal, so
attaching without takeover leaves the Emacs buffer read-only while
another client holds it."
  :type 'boolean
  :group 'herdr)

(defcustom herdr-raw-attach nil
  "Whether terminals attach through `bin/herdr-raw'.
The attachment then receives the pane's own output and the history
herdr keeps, instead of rendered frames, so the terminal buffer holds
that history and scrolls it locally.  It also gives up and takes back
the size as `bin/herdr-yield' does.  It needs `python3' and a herdr
server whose control stream offers pane geometry, geometry release and
output resume; against any other server the attachment runs
`herdr-executable' as before."
  :type 'boolean
  :group 'herdr)

(defcustom herdr-buffer-name-format "*herdr %k: %p %w %b*"
  "Format of the name `herdr-default-buffer-name' gives a terminal buffer.
%k is what runs there, `agent' or `pane'; %p the pane's id; %w the
worktree and %r the project it belongs to; %b the git branch; %l the
terminal's label.  A spec with nothing to say drops out together with
the space before it."
  :type 'string
  :group 'herdr)

(defcustom herdr-buffer-name-function #'herdr-default-buffer-name
  "Function naming the Emacs buffer of an attached terminal.
Called with the terminal's label, the directory it works in, its pane
id and the agent running there; all but the label may be nil."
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

(defun herdr--terminal-agent-name (terminal)
  "Return the program TERMINAL runs, as its status or argv names it."
  (or (alist-get 'app (alist-get 'status terminal))
      (when-let* ((program (car (alist-get 'argv terminal))))
        (file-name-nondirectory program))))

(defun herdr--terminal-entry (terminal)
  "Return herdr-core TERMINAL as a herdr agent entry.
A terminal stands for its own pane and tab; its `ws' label names the
workspace it belongs to."
  (let* ((address (alist-get 'address terminal))
         (status (alist-get 'status terminal))
         (labels (alist-get 'labels terminal))
         (title (alist-get 'title terminal))
         (agent (herdr--terminal-agent-name terminal)))
    `((terminal_id . ,address)
      (pane_id . ,address)
      (tab_id . ,address)
      (workspace_id . ,(alist-get 'ws labels))
      (name . ,(alist-get 'name terminal))
      (agent . ,agent)
      (display_agent . ,agent)
      (title . ,(alist-get 'title status))
      (terminal_title . ,title)
      (terminal_title_stripped . ,title)
      (agent_status . ,(or (alist-get 'state status) "unknown"))
      (interactive_ready . ,(and status t))
      (state_change_seq . ,(alist-get 'turn terminal))
      (revision . ,(or (alist-get 'status_ms terminal) 0))
      (tokens . ,labels)
      (cwd . ,(alist-get 'cwd terminal))
      (foreground_cwd . ,(alist-get 'cwd (alist-get 'foreground terminal))))))

(defun herdr--terminal-agent-p (terminal)
  "Return non-nil when TERMINAL runs an agent: one reporting its status."
  (or (alist-get 'status terminal) (alist-get 'template terminal)))

(defun herdr-agents ()
  "Return the herdr-core terminals running agents, as agent entries."
  (mapcar #'herdr--terminal-entry
          (cl-remove-if-not #'herdr--terminal-agent-p (herdr-terminals))))

(defun herdr-agent-get (target)
  "Return the agent entry of the herdr-core terminal TARGET."
  (herdr--terminal-entry (herdr-api-terminal-get target)))

(defun herdr-panes ()
  "Return every herdr-core terminal as a pane entry."
  (mapcar #'herdr--terminal-entry (herdr-terminals)))

(defun herdr-tabs ()
  "Return every herdr-core terminal as a tab entry."
  (herdr-panes))

(defun herdr-workspaces ()
  "Return the workspaces the herdr-core terminals' `ws' labels name."
  (let (counts)
    (dolist (pane (herdr-panes))
      (when-let* ((workspace (alist-get 'workspace_id pane)))
        (cl-incf (alist-get workspace counts 0 nil #'equal))))
    (mapcar (lambda (count)
              `((workspace_id . ,(car count))
                (label . ,(car count))
                (pane_count . ,(cdr count))))
            (nreverse counts))))

(defun herdr-snapshot ()
  "Return the full herdr session snapshot."
  (alist-get 'snapshot (herdr-api-session-snapshot)))

(defcustom herdr-workspace-label-function #'herdr-default-workspace-label
  "Function returning the herdr workspace a directory's sessions belong in.
It is called with a directory and returns the workspace's label.  An
editor that groups work into workspaces of its own should return the
name of the one owning the directory, so the two line up."
  :type 'function
  :group 'herdr)

(defun herdr-default-workspace-label (directory)
  "Return the herdr workspace label for DIRECTORY: its own name."
  (file-name-nondirectory (directory-file-name (expand-file-name directory))))

(defun herdr-workspace-label (directory)
  "Return the herdr workspace label DIRECTORY's sessions belong in."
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

(defun herdr-workspace-id (label)
  "Return the id of the herdr workspace labelled LABEL, or nil."
  (when label
    (alist-get 'workspace_id
               (cl-find-if (lambda (workspace)
                             (equal (alist-get 'label workspace) label))
                           (herdr-workspaces)))))

(defvar herdr--open-tab-cleanup-failed-function nil)

(cl-defun herdr-open-tab (&key cwd label workspace env focus fresh)
  "Open a tab labelled LABEL in the herdr workspace labelled WORKSPACE.
CWD is its working directory.  Creates that workspace when it does not
exist yet, or always with FRESH non-nil, and labels the tab it comes
with rather than leaving an empty one behind.  Without a WORKSPACE the
tab goes to the focused workspace, or to a new one when the session has
none.  The reply carries `root_pane' and `tab'."
  (let ((id (and (not fresh) (herdr-workspace-id workspace))))
    (if (or id (and (not workspace) (not fresh) (herdr-workspaces)))
        (herdr-api-tab-create :cwd cwd :label label :env env
                              :workspace-id id :focus focus)
      (let ((created (herdr-api-workspace-create
                      :cwd cwd :label (or workspace label) :env env :focus focus)))
        (condition-case err
            (progn
              (when-let* ((label label)
                          (tab (alist-get 'tab created)))
                (herdr-api-tab-rename label (alist-get 'tab_id tab)))
              created)
          (error
           (when-let* ((workspace-id
                        (or (alist-get 'workspace_id (alist-get 'workspace created))
                            (alist-get 'workspace_id (alist-get 'tab created))
                            (alist-get 'workspace_id (alist-get 'root_pane created))
                            (when-let* ((tab-id (alist-get 'tab_id (alist-get 'tab created))))
                              (car (split-string tab-id ":" t))))))
             (condition-case nil
                 (herdr-api-workspace-close workspace-id)
               (error
                (when herdr--open-tab-cleanup-failed-function
                  (funcall herdr--open-tab-cleanup-failed-function created)))))
           (signal (car err) (cdr err))))))))

(defun herdr-pane-run (pane-id command)
  "Type COMMAND into PANE-ID and press Enter in one input.
This is what `herdr pane run' does."
  (herdr-api-pane-send-input pane-id :text command :keys ["enter"]))

(defun herdr-pane-text (pane-id &optional source lines)
  "Return terminal output of PANE-ID.
SOURCE is one of `visible' (default), `recent', `recent_unwrapped'
or `detection'.  LINES limits how many lines are returned."
  (alist-get 'text
             (alist-get 'read
                        (herdr-api-pane-read pane-id (symbol-name (or source 'visible))
                                             :lines lines))))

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

(defun herdr--raw-program ()
  "Return the path of `bin/herdr-raw' when it can run, or nil."
  (when-let* ((library (locate-library "herdr"))
              (script (expand-file-name "bin/herdr-raw" (file-name-directory library)))
              ((file-executable-p script)))
    script))

(defconst herdr--raw-features '("pane_geometry" "geometry_release" "output_resume")
  "Control stream features `bin/herdr-raw' needs from the server.")

(defun herdr--raw-herdr ()
  "Return the herdr `bin/herdr-raw' runs.
It is the herdr `bin/herdr-yield' stands in for, or `herdr-executable'."
  (if (equal (file-name-nondirectory herdr-executable) "herdr-yield")
      (or (getenv "HERDR_YIELD_BIN") "herdr")
    herdr-executable))

(defun herdr--raw-client-p (program)
  "Return non-nil when PROGRAM has the `control' command `bin/herdr-raw' runs.
A herdr without it prints its general usage for `control --help'."
  (with-temp-buffer
    (and (ignore-errors
           (let ((default-directory temporary-file-directory))
             (eql 0 (call-process program nil t nil "control" "--help"))))
         (progn (goto-char (point-min))
                (search-forward "Usage: herdr control" nil t)))))

(defun herdr--raw-supported-p (session)
  "Return non-nil when `bin/herdr-raw' can attach on SESSION.
SESSION's server offers the control features it needs, and the herdr
it runs has the `control' command to reach them; it falls back to
`herdr-executable' otherwise."
  (and (condition-case nil
           (herdr-with-session session
             (let ((features (alist-get 'control_features
                                        (alist-get 'capabilities (herdr-api-ping)))))
               (seq-every-p (lambda (feature) (member feature features))
                            herdr--raw-features)))
         (herdr-error nil))
       (herdr--raw-client-p (herdr--raw-herdr))))

(defun herdr--raw-environment ()
  "Return the environment entries `bin/herdr-raw' runs herdr by.
It runs `herdr--raw-herdr', and falls back to `herdr-executable'."
  (list (concat "HERDR_RAW_HERDR=" (herdr--raw-herdr))
        (concat "HERDR_RAW_FALLBACK=" herdr-executable)))

(defun herdr-attach-command (terminal-id &optional takeover session)
  "Return the command attaching TERMINAL-ID with TAKEOVER on SESSION.
SESSION defaults to `herdr-session'.  With `herdr-raw-attach' the
command runs `bin/herdr-raw' when the server supports it."
  (let ((program (or (and herdr-raw-attach
                          (herdr--raw-supported-p session)
                          (herdr--raw-program))
                     herdr-executable)))
    `(,program "--session" ,(or (herdr-session-name session) "default")
               "terminal" "attach" ,terminal-id
               ,@(when takeover '("--takeover")))))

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

(defun herdr-default-buffer-name (label &optional directory pane agent)
  "Return the buffer name for terminal LABEL working in DIRECTORY.
PANE is its pane id and AGENT what runs there; `herdr-buffer-name-format'
lays them out, so the terminal reads as *herdr agent: wF3:p1 app main*."
  (let ((name (format-spec
               herdr-buffer-name-format
               `((?k . ,(if agent "agent" "pane"))
                 (?p . ,(or pane ""))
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

(defvar-local herdr--yield nil
  "Whether this attachment through `herdr-yield' was last told it is shown.
One of `shown', `hidden' and `unknown'; nil for any other attachment.")
(put 'herdr--yield 'permanent-local t)

(defvar-local herdr--raw nil
  "Non-nil when this attachment runs through `bin/herdr-raw'.
Its buffer then holds the terminal's history itself.")
(put 'herdr--raw 'permanent-local t)

(defvar-local herdr-terminal-id nil
  "Id of the herdr terminal this buffer shows.")
(put 'herdr-terminal-id 'permanent-local t)

(defvar-local herdr-terminal-session nil
  "Session designator of the herdr server this buffer's terminal lives on.")
(put 'herdr-terminal-session 'permanent-local t)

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
    "\\`server shut down: terminal [^ ]+ exited\\'"
    "\\`server shut down: live update in progress")
  "Regexps matching the CLI lines that end a terminal without a fault.
An attachment ends when the pane it shows does, and the process behind
that pane ending - an agent given \\[universal-argument] \\`C-d', a shell
told to exit - is the terminal running its course rather than anything
going wrong, as is a live handoff replacing the server under it.  A
line matching none of these is reported."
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
            (let ((summary (format "Herdr %s / %s: %s"
                                   (or (herdr-session-name herdr-terminal-session) "default")
                                   herdr-terminal-id reason))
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
Herdr's own client also reports focus for the pane, but only speaks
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

(defcustom herdr-scroll-read-only t
  "Whether a read-only Ghostel attachment scrolls the history herdr keeps.
An attachment's buffer holds only its terminal's screen; what scrolled
off it stays with herdr, which the wheel reaches while keys go to the
terminal.  Non-nil sends the wheel, the scroll commands, line motion and
a mouse drag past the buffer's edge there in `ghostel-emacs-mode' too.
An attachment through `herdr-raw-attach' holds the history itself and
scrolls it as any buffer does."
  :type 'boolean
  :group 'herdr)

(declare-function ghostel--mouse-event "ext:ghostel-module" (term action button row col mods))
(defvar ghostel--input-mode)
(defvar mouse-scroll-delay)

(defcustom herdr-wheel-lines 3
  "Lines herdr scrolls a terminal for one wheel step.
Set it to herdr's `mouse_scroll_lines'."
  :type 'natnum
  :group 'herdr)

(defun herdr--scroll-history-p ()
  "Return non-nil when scrolling this buffer scrolls herdr's history."
  (and herdr-scroll-read-only
       herdr-terminal-id
       (not herdr--raw)
       (derived-mode-p 'ghostel-mode)
       (eq (bound-and-true-p ghostel--input-mode) 'emacs)
       (bound-and-true-p ghostel--term)))

(defun herdr--scroll-history (lines)
  "Scroll herdr's history of this buffer's terminal LINES lines back.
Negative LINES scroll forward, toward the live screen.  Returns non-nil
when the terminal took the wheel steps doing so."
  (let ((sent nil))
    (dotimes (_ (ceiling (abs lines) herdr-wheel-lines) sent)
      (when (ghostel--mouse-event ghostel--term 0 (if (> lines 0) 4 5) 0 0 0)
        (setq sent t)))))

(defun herdr--page-lines (arg)
  "Return the lines `scroll-up' scrolls for ARG."
  (pcase arg
    ('nil (max 1 (- (window-body-height) next-screen-context-lines)))
    ('- (- (herdr--page-lines nil)))
    (_ (prefix-numeric-value arg))))

(defun herdr--ghostel-scroll-event (function event button)
  "Call FUNCTION with EVENT and BUTTON, or scroll herdr's history instead.
Ghostel forwards the wheel only while keys reach the terminal."
  (or (funcall function event button)
      (and (herdr--scroll-history-p)
           (herdr--scroll-history
            (if (eq button 4) herdr-wheel-lines (- herdr-wheel-lines))))))

(defun herdr--scroll-up (function &optional arg)
  "Call FUNCTION with ARG, or scroll herdr's history forward instead."
  (unless (and (herdr--scroll-history-p)
               (herdr--scroll-history (- (herdr--page-lines arg))))
    (funcall function arg)))

(defun herdr--scroll-down (function &optional arg)
  "Call FUNCTION with ARG, or scroll herdr's history back instead."
  (unless (and (herdr--scroll-history-p)
               (herdr--scroll-history (herdr--page-lines arg)))
    (funcall function arg)))

(defun herdr--half-page-lines (count)
  "Return the lines evil's half-page scroll moves for COUNT."
  (if (and count (> count 0)) count (max 1 (/ (window-body-height) 2))))

(defun herdr--evil-scroll-up (function &optional count)
  "Call FUNCTION with COUNT, or scroll herdr's history back half a page."
  (unless (and (herdr--scroll-history-p)
               (herdr--scroll-history (herdr--half-page-lines count)))
    (funcall function count)))

(defun herdr--evil-scroll-down (function &optional count)
  "Call FUNCTION with COUNT, or scroll herdr's history forward half a page."
  (unless (and (herdr--scroll-history-p)
               (herdr--scroll-history (- (herdr--half-page-lines count))))
    (funcall function count)))

(defun herdr--last-row ()
  "Return the line number of the screen's last row.
The newline ending that row opens no row of its own."
  (save-excursion
    (goto-char (point-max))
    (when (and (bolp) (not (bobp)))
      (forward-line -1))
    (line-number-at-pos)))

(defun herdr--scroll-history-to (end)
  "Scroll herdr's history of this buffer's terminal to END, `top' or `bottom'.
Returns non-nil when herdr did."
  (condition-case nil
      (herdr-with-session herdr-terminal-session
        (when-let* ((pane (seq-find (lambda (pane)
                                      (equal (alist-get 'terminal_id pane)
                                             herdr-terminal-id))
                                    (herdr-panes))))
          (herdr-api-pane-scroll
           (if (eq end 'top)
               (or (alist-get 'max_offset_from_bottom (alist-get 'scroll pane)) 0)
             0)
           (alist-get 'pane_id pane))
          t))
    (herdr-error nil)))

(defun herdr--beginning-of-buffer (function &rest args)
  "Call FUNCTION with ARGS after scrolling herdr's history to its top."
  (when (herdr--scroll-history-p)
    (herdr--scroll-history-to 'top))
  (apply function args))

(defun herdr--end-of-buffer (function &rest args)
  "Call FUNCTION with ARGS after scrolling herdr's history to its bottom.
Point stops on the screen's last row."
  (if (not (herdr--scroll-history-p))
      (apply function args)
    (herdr--scroll-history-to 'bottom)
    (apply function args)
    (goto-char (point-min))
    (forward-line (1- (herdr--last-row)))))

(defun herdr--evil-goto-line (function &optional count &rest args)
  "Call FUNCTION with COUNT and ARGS, scrolling herdr's history to its bottom.
Point stops on the screen's last row."
  (if (or count (not (herdr--scroll-history-p)))
      (apply function count args)
    (herdr--scroll-history-to 'bottom)
    (apply function count args)
    (goto-char (point-min))
    (forward-line (1- (herdr--last-row)))))

(defun herdr--evil-goto-first-line (function &optional count &rest args)
  "Call FUNCTION with COUNT and ARGS, scrolling herdr's history to its top."
  (when (and (null count) (herdr--scroll-history-p))
    (herdr--scroll-history-to 'top))
  (apply function count args))

(defun herdr--line-move (function arg &rest args)
  "Call FUNCTION with ARG and ARGS, scrolling herdr's history past an edge.
Point moves as far as the screen goes, and the lines beyond it scroll
the history under it."
  (if (not (herdr--scroll-history-p))
      (apply function arg args)
    (let* ((target (+ (line-number-at-pos) arg))
           (last (herdr--last-row))
           (past (cond ((< target 1) (- 1 target))
                       ((> target last) (- last target))
                       (t 0))))
      (unless (= arg (- past))
        (apply function (+ arg past) args))
      (unless (or (zerop past) (herdr--scroll-history past))
        (signal (if (> past 0) 'beginning-of-buffer 'end-of-buffer) nil)))))

(defun herdr--mouse-scroll (function window jump &rest args)
  "Call FUNCTION with WINDOW, JUMP and ARGS, or scroll herdr's history.
A drag past WINDOW's edge scrolls until new input arrives."
  (if (with-current-buffer (window-buffer window) (herdr--scroll-history-p))
      (with-current-buffer (window-buffer window)
        (while (and (herdr--scroll-history (- jump))
                    (sit-for mouse-scroll-delay))))
    (apply function window jump args)))

(advice-add 'ghostel--forward-scroll-event :around #'herdr--ghostel-scroll-event)
(advice-add 'scroll-up :around #'herdr--scroll-up)
(advice-add 'scroll-down :around #'herdr--scroll-down)
(advice-add 'evil-scroll-up :around #'herdr--evil-scroll-up)
(advice-add 'evil-scroll-down :around #'herdr--evil-scroll-down)
(advice-add 'line-move :around #'herdr--line-move)
(advice-add 'beginning-of-buffer :around #'herdr--beginning-of-buffer)
(advice-add 'end-of-buffer :around #'herdr--end-of-buffer)
(advice-add 'evil-goto-first-line :around #'herdr--evil-goto-first-line)
(advice-add 'evil-goto-line :around #'herdr--evil-goto-line)
(advice-add 'mouse-scroll-subr :around #'herdr--mouse-scroll)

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

(defun herdr--terminal-agent (terminal-id session)
  "Return the agent herdr runs in TERMINAL-ID on SESSION, or nil."
  (condition-case nil
      (herdr-with-session session
        (alist-get 'agent (seq-find (lambda (agent)
                                      (equal (alist-get 'terminal_id agent) terminal-id))
                                    (herdr-agents))))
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

(defun herdr-claim-buffer (buffer terminal-id &optional session agent)
  "Mark BUFFER as showing TERMINAL-ID on SESSION's server.
AGENT names what runs there, asked of herdr when nil; see
`herdr-pinned-agents'.
SESSION defaults to the server in scope, named after the session that
answers on it, so what the buffer says it is and where it is reached
cannot drift apart.  `herdr-buffer-functions' then sees the buffer."
  (when (buffer-live-p buffer)
    (let* ((server (if session
                       (herdr-session-server-key session)
                     (herdr-server-key)))
           (session (or session (herdr-session-for-socket server) herdr-session)))
      (with-current-buffer buffer
        (setq herdr-terminal-id terminal-id
              herdr-terminal-session session
              herdr-terminal-server-key server))
      (when (or herdr-pinned-agents herdr-drawn-cursor-agents)
        (herdr--agent-modes buffer (or agent (herdr--terminal-agent terminal-id session)))))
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
                                      pane agent)
  "Return a buffer name for LABEL that no other terminal answers to.
SERVER-KEY identifies the server terminal identity belongs to,
DIRECTORY is where the terminal works, PANE its pane id and AGENT what
runs there.  A taken name gets a counter.  Signals when TERMINAL-ID is
the one already there."
  (let* ((base (funcall herdr-buffer-name-function label directory pane agent))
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
A pane keeps reporting where its process sits even once nothing answers
for it - a worktree removed, a checkout trashed - and a buffer holding
one as its `default-directory' takes down everything that consults it,
from the mode hooks that run on attach to every later command."
  (when (and (stringp directory)
             (not (string-empty-p directory))
             (file-accessible-directory-p directory))
    (file-name-as-directory (expand-file-name directory))))

(cl-defun herdr-attach-terminal (terminal-id &key (session herdr-session)
                                             label directory takeover display
                                             agent pane)
  "Attach TERMINAL-ID on SESSION to an Emacs terminal buffer.
LABEL, PANE and AGENT name the buffer, DIRECTORY sets its
`default-directory' when one still answers for it, TAKEOVER claims input
ownership, and DISPLAY shows the buffer when non-nil.  AGENT names what
runs there, as `herdr-claim-buffer' takes it.  Returns the buffer."
  (let* ((herdr-session session)
         (herdr-socket-path nil)
         (server (herdr-session-server-key session))
         (name (herdr--free-buffer-name (or label terminal-id) terminal-id
                                        server directory pane agent)))
    (when-let* ((existing (get-buffer name)))
      (kill-buffer existing))
    (let* ((buffer (get-buffer-create name))
           (command (herdr-attach-command terminal-id takeover session))
           (start (and (string-match-p "herdr-\\(?:yield\\|raw\\)\\'" (car command))
                       (if (and display (seq-some #'frame-focus-state (visible-frame-list)))
                           'shown
                         'hidden))))
      (with-current-buffer buffer
        (setq herdr-terminal-id terminal-id
              herdr-terminal-session session
              herdr-terminal-server-key server)
        (if-let* ((live (herdr-live-directory directory)))
            (setq default-directory live)
          (when directory
            (message "herdr: %s works in %s, which is gone"
                     (or label terminal-id)
                     (abbreviate-file-name directory)))))
      (let ((process-environment
             (append (and (string-suffix-p "herdr-raw" (car command))
                          (herdr--raw-environment))
                     (and start
                          (list (concat "HERDR_YIELD_START="
                                        (if (eq start 'shown) "show" "hide"))))
                     process-environment)))
        (setq buffer (herdr--terminal-exec buffer (car command) (cdr command))))
      (with-current-buffer buffer
        (setq herdr--buffer-name (buffer-name))
        (setq herdr--raw (string-suffix-p "herdr-raw" (car command)))
        (setq herdr--yield start))
      (herdr-claim-buffer buffer terminal-id session agent)
      (when display (herdr-display-buffer buffer))
      (herdr--yield-sync)
      (run-with-timer herdr-appearance-retry-delay nil #'herdr-tell-appearance)
      buffer)))

;;;; Yielding the size

(defun herdr--shown-p (buffer)
  "Non-nil when a window on a visible frame of any terminal shows BUFFER.
`get-buffer-window' with `visible' looks only at the selected frame's
terminal, so a GUI frame and a tty client's frame would hide each other."
  (seq-some (lambda (window) (eq (frame-visible-p (window-frame window)) t))
            (get-buffer-window-list buffer nil t)))

(defun herdr--yield-sync (&rest _)
  "Tell every attachment through `herdr-yield' whether Emacs shows it.
One a window shows while an Emacs frame has focus keeps Emacs's size;
the rest hand it to whichever other client looks at their tab."
  (let ((focused (seq-some #'frame-focus-state (visible-frame-list)))
        revealed)
    (dolist (buffer (buffer-list))
      (when-let* ((state (buffer-local-value 'herdr--yield buffer))
                  (process (get-buffer-process buffer))
                  ((process-live-p process)))
        (let ((wanted (if (and focused (herdr--shown-p buffer))
                          'shown
                        'hidden)))
          (unless (eq state wanted)
            (when (eq wanted 'shown)
              (setq revealed t))
            (with-current-buffer buffer
              (setq herdr--yield wanted)
              (herdr-terminal-send (format "\e_herdr-yield;%s\e\\"
                                           (if (eq wanted 'shown) "show" "hide"))))))))
    (when revealed
      (run-with-timer 0 nil #'herdr-tell-appearance))))

(add-hook 'window-buffer-change-functions #'herdr--yield-sync)
(add-function :after after-focus-change-function #'herdr--yield-sync)

;;;; Telling agents the appearance

(defcustom herdr-appearance-agents '("claude")
  "Agents an attached terminal tells whether Emacs is light or dark.
Herdr passes a pane the color scheme its own terminal clients report,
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
  "Return the live attachments whose agent was not told APPEARANCE.
One `herdr-yield' hides drops its input, so it waits until shown."
  (seq-filter (lambda (buffer)
                (and (buffer-local-value 'herdr-terminal-id buffer)
                     (not (eq (buffer-local-value 'herdr--yield buffer) 'hidden))
                     (not (eq (buffer-local-value 'herdr--appearance buffer)
                              appearance))
                     (process-live-p (get-buffer-process buffer))))
              (buffer-list)))

(defvar herdr-host-theme-duration 2
  "Seconds the client reporting Emacs's colors to herdr stays attached.
It is terminated then, and killed a second later if still running.")

(defvar herdr--host-themes (make-hash-table :test #'equal)
  "Map from herdr session name to the colors last reported to it.
Each value is a list (FOREGROUND BACKGROUND PROCESS).")

(defun herdr--host-colors ()
  "Return the default face's colors as OSC color specs, or nil.
The value is a cons of the foreground and background specs."
  (cl-flet ((spec (color)
              (when-let* ((values (and color
                                       (or (color-values-from-color-spec color)
                                           (color-values color)))))
                (apply #'format "rgb:%04x/%04x/%04x" values))))
    (when-let* ((fg (spec (face-foreground 'default nil t)))
                (bg (spec (face-background 'default nil t))))
      (cons fg bg))))

(defun herdr--host-theme-filter (colors appearance)
  "Return a process filter answering a herdr client's color queries.
COLORS is a cons of foreground and background specs; APPEARANCE is
`light' or `dark'."
  (let ((pending ""))
    (lambda (process output)
      (setq pending (concat pending output))
      (let ((start 0))
        (while (string-match
                "\e\\]\\(1[01]\\);\\?\\(?:\a\\|\e\\\\\\)\\|\e\\[\\?996n" pending start)
          (setq start (match-end 0))
          (process-send-string
           process
           (pcase (match-string 1 pending)
             ("10" (format "\e]10;%s\e\\" (car colors)))
             ("11" (format "\e]11;%s\e\\" (cdr colors)))
             (_ (if (eq appearance 'dark) "\e[?997;1n" "\e[?997;2n")))))
        (setq pending (substring pending (max start (- (length pending) 16))))))))

(defun herdr--report-host-theme (name buffers)
  "Report Emacs's colors as the host theme of the herdr session NAME.
Herdr paints panes after the theme its foreground client reports, and
an attachment reports none, so a throwaway full client attaches long
enough to answer herdr's color queries.  BUFFERS are the session's
attachments; the first one shown lends the client its size.  Another
client may report its own theme after this one detaches, so the same
colors are reported again unless their reporter is still attached."
  (when-let* ((colors (herdr--host-colors))
              (appearance (herdr--appearance)))
    (let ((last (gethash name herdr--host-themes)))
      (unless (and (equal (list (car colors) (cdr colors)) (seq-take last 2))
                   (process-live-p (nth 2 last)))
        (when (process-live-p (nth 2 last))
          (delete-process (nth 2 last)))
        (let* ((window (seq-some (lambda (buffer) (get-buffer-window buffer t))
                                 buffers))
               (process-environment
                (cons "TERM=xterm-ghostty"
                      (seq-remove (lambda (variable)
                                    (string-prefix-p "HERDR_" variable))
                                  process-environment)))
               (process (make-process
                         :name (format "herdr-host-theme-%s" name)
                         :command (list herdr-executable "--session" name)
                         :connection-type 'pty
                         :noquery t
                         :filter (herdr--host-theme-filter colors appearance)
                         :sentinel #'ignore)))
          (set-process-window-size process
                                   (if window (window-body-height window) 60)
                                   (if window (window-body-width window) 200))
          (puthash name (list (car colors) (cdr colors) process) herdr--host-themes)
          (run-with-timer herdr-host-theme-duration nil
                          (lambda ()
                            (when (process-live-p process)
                              (signal-process process 'TERM)
                              (run-with-timer 1 nil #'delete-process process)))))))))

(defun herdr-tell-appearance (&rest _)
  "Tell each attached agent of `herdr-appearance-agents' Emacs's appearance.
The report is the one a terminal sends an application that asked to
hear of color scheme changes: CSI ? 997 ; 1 n for dark, 2 for light.
Each herdr session with an attachment hears Emacs's colors as well."
  (pcase-dolist (`(,name . ,buffers)
                 (seq-group-by
                  (lambda (buffer)
                    (or (herdr-session-name
                         (buffer-local-value 'herdr-terminal-session buffer))
                        "default"))
                  (seq-filter (lambda (buffer)
                                (and (buffer-local-value 'herdr-terminal-id buffer)
                                     (process-live-p (get-buffer-process buffer))))
                              (buffer-list))))
    (condition-case err
        (herdr--report-host-theme name buffers)
      (error (let ((inhibit-message t))
               (message "herdr: reporting colors to %s: %s"
                        name (error-message-string err))))))
  (when-let* ((appearance (herdr--appearance)))
    (pcase-dolist (`(,session . ,buffers)
                   (seq-group-by (lambda (buffer)
                                   (buffer-local-value 'herdr-terminal-session buffer))
                                 (herdr--appearance-pending appearance)))
      (let ((agents (condition-case nil
                        (herdr-with-session session (herdr-agents))
                      (herdr-error nil))))
        (dolist (buffer buffers)
          (let* ((terminal-id (buffer-local-value 'herdr-terminal-id buffer))
                 (agent (seq-find (lambda (agent)
                                    (equal (alist-get 'terminal_id agent) terminal-id))
                                  agents)))
            (when (member (alist-get 'agent agent) herdr-appearance-agents)
              (with-current-buffer buffer
                (setq herdr--appearance appearance)
                (herdr-terminal-send
                 (if (eq appearance 'dark) "\e[?997;1n" "\e[?997;2n"))))))))))

(add-hook 'enable-theme-functions #'herdr-tell-appearance)

;;;; Completion

(defun herdr-follow-labels (entries)
  "Rename the terminal buffers ENTRIES show after the labels they go by now.
An agent's label moves when it titles its conversation or sheds the
placeholder name it launched under; its buffer keeps the name herdr gave
it until then.  A buffer renamed by hand is left as it is."
  (dolist (entry entries)
    (let ((directory (herdr-entry-directory entry))
          (pane (alist-get 'pane_id entry))
          (agent (alist-get 'agent entry)))
      (when-let* ((target (herdr--entry-target entry))
                  (buffer (herdr-terminal-buffer (cdr target) (car target)))
                  (given (buffer-local-value 'herdr--buffer-name buffer))
                  ((equal (buffer-name buffer) given))
                  (label (herdr--entry-label entry))
                  ((not (equal (funcall herdr-buffer-name-function
                                        label directory pane agent)
                               given)))
                  (name (ignore-error user-error
                          (herdr--free-buffer-name label (cdr target) (car target)
                                                   directory pane agent))))
        (with-current-buffer buffer
          (rename-buffer name)
          (setq herdr--buffer-name name))))))

(defcustom herdr-workspace-follows-agent t
  "Whether a workspace holding one agent alone goes by that agent's label.
The workspace is renamed whenever the label moves, as its buffer is."
  :type 'boolean
  :group 'herdr)

(defun herdr-follow-workspace-labels (entries workspaces)
  "Rename WORKSPACES that hold one agent of ENTRIES alone after its label.
WORKSPACES is a table of workspace records keyed by server key and
workspace id; a renamed record takes the new label."
  (when herdr-workspace-follows-agent
    (dolist (entry entries)
      (when-let* (((alist-get 'agent entry))
                  (server (herdr--entry-server entry))
                  (id (alist-get 'workspace_id entry))
                  (workspace (gethash (cons server id) workspaces))
                  ((eql (alist-get 'pane_count workspace) 1))
                  (label (herdr--entry-label entry))
                  ((not (equal label (alist-get 'label workspace)))))
        (ignore-error herdr-error
          (let ((herdr-socket-path server))
            (herdr-api-workspace-rename label id))
          (setf (alist-get 'label workspace) label))))))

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
That is the title its name was given as, kept in its pane's `title'
token, while the name is still that title's slug; otherwise what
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
  "Return a short label for pane or agent ENTRY."
  (or (herdr-agent-entry-title entry)
      (alist-get 'label entry)
      (herdr--terminal-label entry)
      (alist-get 'agent entry)
      (alist-get 'pane_id entry)))

(defun herdr-entry-directory (entry)
  "Return the directory pane or agent ENTRY is working in.
Herdr reports both where the pane was opened and where its foreground
process actually sits, and an agent that moves itself — into a worktree,
say — only moves the latter."
  (let ((foreground (alist-get 'foreground_cwd entry))
        (start (alist-get 'cwd entry)))
    (cond ((and (stringp foreground) (not (string-empty-p foreground)))
           foreground)
          ((and (stringp start) (not (string-empty-p start))) start))))

(defvar herdr-entry-annotation-functions nil
  "Functions adding annotation fields to a session entry.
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
            (alist-get 'pane_id entry)
            (herdr--entry-label entry))))

(defun herdr--entry-session-label (entry)
  "Return the session ENTRY lives on, once more than one is in play."
  (when (cdr (herdr-known-sessions))
    (or (herdr-session-name (alist-get 'session entry)) "shared")))

(defun herdr--entry-annotation (entry)
  "Return the completion annotation for pane or agent ENTRY."
  (string-join
   (delq nil (append (list (herdr--entry-session-label entry)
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
      (user-error "No matching herdr %s" (or require-agent "sessions")))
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

;;;; Sessions

(defvar herdr-session-functions '(herdr-agent-sessions)
  "Functions returning lists of session entries for `herdr-jump'.
Entries are alists; `kind' names the group they appear under and
`buffer' points at the Emacs buffer showing them, when one exists.")

(defvar herdr--keep-names t
  "Non-nil when `herdr-agent-sessions' keeps the names its agents go by.")

(defvar herdr--session-read-functions nil
  "Functions called with SESSION and ERROR once each session has been read.
ERROR is nil when SESSION answered, and the error it failed with when
`herdr--session-entries' skipped it.")

(defvar herdr-entries-in-scope-function #'herdr-sessions
  "Function answering with the entries a command reads a target from.
A dashboard binds this to the entries it shows, so a command reading a
target offers what is on screen — the project it is scoped to, and what
its filters left — rather than every session the servers report.")

(defun herdr-entries-in-scope ()
  "Return the session entries a command should read a target from."
  (funcall herdr-entries-in-scope-function))

(defun herdr--pane-labels ()
  "Return the manual label of every pane, keyed by pane id.
Herdr reports an agent without the label of the pane it occupies, and
the label is where a pane records durable state of its own."
  (let ((labels (make-hash-table :test #'equal)))
    (dolist (pane (herdr-panes) labels)
      (when-let* ((label (alist-get 'label pane)))
        (puthash (alist-get 'pane_id pane) label labels)))))

(defun herdr-agent-sessions ()
  "Return the agents of the herdr session in scope as session entries.
Each carries `pane_label', the manual label of the pane it occupies."
  (let* ((labels (herdr--pane-labels))
         (entries (mapcar (lambda (agent)
                            (append `((kind . "herdr")
                                      (session . ,herdr-session)
                                      (server_key . ,(herdr-server-key))
                                      (pane_label . ,(gethash (alist-get 'pane_id agent)
                                                              labels)))
                                    agent))
                          (herdr-agents))))
    (if (and herdr--keep-names (fboundp 'herdr-agent-keep-names))
        (herdr-agent-keep-names entries)
      entries)))

(defun herdr--session-entries ()
  "Return the entries of every session in `herdr-all-sessions'.
A session whose read fails is skipped whole rather than started, and
`herdr--session-read-functions' learn how each read went."
  (apply #'append
         (mapcar
          (lambda (session)
            (let ((herdr-socket-path (if (equal session herdr-session)
                                         herdr-socket-path
                                       nil))
                  (herdr-session (or session herdr-session)))
              (condition-case error
                  (let ((entries (apply #'append (mapcar #'funcall herdr-session-functions))))
                    (run-hook-with-args 'herdr--session-read-functions session nil)
                    (mapcar (lambda (entry)
                              (let ((entry (copy-alist entry)))
                                (if (assq 'server_key entry)
                                    (when (null (alist-get 'server_key entry))
                                      (setf (alist-get 'server_key entry) (herdr-server-key)))
                                  (setf (alist-get 'server_key entry) (herdr-server-key)))
                                entry))
                            entries))
                (herdr-error
                 (run-hook-with-args 'herdr--session-read-functions session error)
                 nil))))
          (herdr-all-sessions))))

(defun herdr-sessions ()
  "Return every running session, one entry per terminal.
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
  "Move composite session TARGET to the front of the recent list."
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
  "Drop recent session targets that are absent from ENTRIES."
  (let ((targets (delq nil (mapcar #'herdr--entry-target entries))))
    (setq herdr--recent-session-targets
          (cl-remove-if-not (lambda (target) (member target targets))
                            herdr--recent-session-targets))))

(defun herdr-retarget-terminals (server-key renames)
  "Follow the terminals SERVER-KEY renumbered, given as RENAMES.
RENAMES is an alist from each old terminal id to its new one.  A live
handoff keeps a pane's process and gives its terminal a new id, so
every buffer and recent target naming an old one is moved to the new
one, and an attachment through `herdr-yield' is told where to reconnect."
  (dolist (buffer (buffer-list))
    (when-let* (((equal (buffer-local-value 'herdr-terminal-server-key buffer)
                        server-key))
                (new (cdr (assoc (buffer-local-value 'herdr-terminal-id buffer)
                                 renames))))
      (with-current-buffer buffer
        (setq herdr-terminal-id new)
        (when (and herdr--yield (process-live-p (get-buffer-process buffer)))
          (herdr-terminal-send (format "\e_herdr-yield;target;%s\e\\" new))))))
  (setq herdr--recent-session-targets
        (mapcar (lambda (target)
                  (if-let* (((equal (car target) server-key))
                            (new (cdr (assoc (cdr target) renames))))
                      (cons server-key new)
                    target))
                herdr--recent-session-targets)))

(defun herdr-visit (entry)
  "Show ENTRY and return its buffer.
An entry that nothing shows yet is attached first, on the server it
came from."
  (let ((buffer
         (if-let* ((buffer (herdr--entry-buffer entry)))
             (progn (pop-to-buffer buffer) buffer)
           (herdr-with-session (alist-get 'session entry)
             (herdr-attach-entry entry)))))
    (when (and buffer (alist-get 'agent entry))
      (herdr--record-session-target (herdr--entry-target entry)))
    buffer))

;;;; Commands

(autoload 'herdr-agent-attach-entry "herdr-agent")
(defvar herdr-attach-functions '(herdr-agent-attach-entry)
  "Functions that may claim an entry before it is attached as a terminal.
Each is called with the pane or agent alist and returns the buffer it
opened, or nil to let the next one try.  The plain terminal attach runs
only when all of them decline.")

(defun herdr-attach-entry (entry &optional session)
  "Attach ENTRY on SESSION and return the buffer showing it.
SESSION defaults to ENTRY's session, then `herdr-session'.
Gives `herdr-attach-functions' the first chance to claim ENTRY."
  (let* ((herdr-session (or session (alist-get 'session entry) herdr-session))
         (herdr-socket-path nil)
         (entry (copy-tree entry)))
    (setf (alist-get 'session entry) herdr-session
          (alist-get 'server_key entry) (herdr-server-key))
    (or (run-hook-with-args-until-success 'herdr-attach-functions entry)
        (herdr-attach-terminal (alist-get 'terminal_id entry)
                               :session herdr-session
                               :label (herdr--entry-label entry)
                               :directory (herdr-entry-directory entry)
                               :takeover herdr-attach-takeover
                               :display t
                               :agent (alist-get 'agent entry)
                               :pane (alist-get 'pane_id entry)))))

;;;###autoload
(defun herdr-attach-agent (agent)
  "Attach the terminal of herdr AGENT to an Emacs buffer.
Offers the agents of the session this directory routes to, read the way
every other agent prompt reads them."
  (interactive (list (herdr-with-session (herdr-session-for)
                       (herdr-read-agent "Attach herdr agent: "
                                         (herdr-agent-sessions)))))
  (herdr-attach-entry agent))

;;;###autoload
(defun herdr-attach-pane (pane)
  "Attach the terminal of herdr PANE to an Emacs buffer.
Offers the plain panes of the session this directory routes to: the
ones running no agent, which `herdr-attach-agent' already offers and
draws far better than a pane row can."
  (interactive
   (list (herdr-with-session (herdr-session-for)
           (let* ((session herdr-session)
                  (panes (cl-remove-if (lambda (pane) (alist-get 'agent pane))
                                       (herdr-panes))))
             (unless panes
               (user-error "Every pane on %s runs an agent; attach one of those"
                           (or (herdr-session-name session) "the shared session")))
             (herdr-read-entry
              "Attach herdr pane: "
              (mapcar (lambda (pane)
                        (append `((kind . "herdr") (session . ,session)) pane))
                      panes))))))
  (herdr-attach-entry pane))

;;;; Attaching a whole session

(defcustom herdr-workspace-open-function nil
  "Function opening an editor workspace for a herdr workspace group.
Called with the workspace alist and the directory its panes work in,
before `herdr-attach-session' attaches that group's terminals.  Its
return value is bound to `herdr-attach-session-workspace' while those
terminals are attached.  Nil attaches everything wherever you are."
  :type '(choice (const :tag "Attach where you are" nil) function)
  :group 'herdr)

(defcustom herdr-attach-session-workspace-policy 'mirror
  "How full herdr sessions are grouped into editor workspaces.
`mirror' preserves each herdr workspace as a separate group.  `merge'
combines entries whose working directories have the same
`herdr-workspace-label'."
  :type '(choice (const :tag "Mirror herdr workspaces" mirror)
                 (const :tag "Merge by editor workspace label" merge))
  :group 'herdr)

(defvar herdr-attach-session-workspace nil
  "Editor workspace selected for the session group being attached.")

(defun herdr-session-layout (&optional all)
  "Return the herdr session's workspaces paired with their entries.
Agents only, unless ALL asks for every pane.  Workspaces with nothing
in them are left out."
  (let* ((tabs (mapcar (lambda (tab)
                         (cons (alist-get 'tab_id tab) (alist-get 'label tab)))
                       (herdr-tabs)))
         (panes (mapcar (lambda (pane)
                          (append `((kind . "herdr")
                                    (session . ,herdr-session)
                                    (server_key . ,(herdr-server-key)))
                                  (unless (alist-get 'label pane)
                                    `((label . ,(cdr (assoc (alist-get 'tab_id pane) tabs)))))
                                  pane))
                        (if all (herdr-panes) (herdr-agents)))))
    (delq nil
          (mapcar (lambda (workspace)
                    (when-let* ((members (cl-remove-if-not
                                          (lambda (pane)
                                            (equal (alist-get 'workspace_id pane)
                                                   (alist-get 'workspace_id workspace)))
                                          panes)))
                      (cons workspace members)))
                  (herdr-workspaces)))))

(defun herdr--session-attachment-layout (layout)
  "Return LAYOUT grouped for full-session attachment."
  (if (not (eq herdr-attach-session-workspace-policy 'merge))
      layout
    (let ((by-label (make-hash-table :test #'equal))
          groups)
      (dolist (group layout)
        (dolist (entry (cdr group))
          (let* ((directory (herdr-entry-directory entry))
                 (label (and directory (herdr-workspace-label directory)))
                 (existing (gethash label by-label)))
            (if existing
                (setcdr existing (nconc (cdr existing) (list entry)))
              (let ((merged (cons (car group) (list entry))))
                (puthash label merged by-label)
                (push merged groups))))))
      (nreverse groups))))

;;;###autoload
(defun herdr-attach-session (&optional session all takeover)
  "Attach the agents of a herdr SESSION in editor workspace groups.
`herdr-attach-session-workspace-policy' controls whether the groups
mirror herdr workspaces or merge by editor workspace label.
`herdr-workspace-open-function' opens each group, and every agent in it
becomes a buffer there.  ALL attaches plain panes too.  Input ownership
stays with herdr's own client unless TAKEOVER says otherwise, so the
attached buffers start as a view of a session someone else is driving.
A stopped SESSION is started first, as `herdr-start-server-if-needed'
would.  Terminals Emacs already shows are left alone.  Returns the
buffers it attached."
  (interactive (list (herdr-read-session "Attach herdr session: ")
                     current-prefix-arg
                     nil))
  (herdr-with-session session
    (condition-case err
        (herdr-start-server-if-needed)
      (herdr-error (user-error "%s" (error-message-string err))))
    (let ((herdr-attach-takeover takeover)
          (buffers nil))
      (dolist (group (herdr--session-attachment-layout
                      (herdr-session-layout all)))
        (let* ((workspace (car group))
               (entries (cdr group))
               (directory (herdr-entry-directory (car entries)))
               (herdr-attach-session-workspace
                (when herdr-workspace-open-function
                  (funcall herdr-workspace-open-function workspace directory))))
          (dolist (entry entries)
            (unless (if-let* ((server-key (alist-get 'server_key entry)))
                        (herdr-terminal-buffer (alist-get 'terminal_id entry) server-key)
                      (herdr-terminal-buffer (alist-get 'terminal_id entry)))
              (push (herdr-attach-entry entry) buffers)))))
      (setq buffers (delq nil (nreverse buffers)))
      (message "Attached %d terminal%s from %s"
               (length buffers) (if (= (length buffers) 1) "" "s")
               (or (herdr-session-name session) "the shared session"))
      buffers)))

;;;###autoload
(defun herdr-jump (session)
  "Jump to a running SESSION, whether or not Emacs already show it."
  (interactive (list (herdr-read-entry "Jump to session: " (herdr-sessions))))
  (herdr-visit session))

(defun herdr--session-designator (name)
  "Return the session designator NAME stands for."
  (pcase name
    ((or "shared" "default") 'shared)
    ("emacs" 'emacs)
    (_ name)))

(defun herdr-available-sessions ()
  "Return the sessions herdr reports running, the shared one first.
A socket left on disk by a server that died is no session."
  (cons 'shared
        (delq nil
              (mapcar (lambda (record)
                        (and (alist-get 'running record)
                             (not (equal (alist-get 'name record) "default"))
                             (alist-get 'name record)))
                      (condition-case nil (herdr-session-list) (herdr-error nil))))))

(defun herdr-all-sessions ()
  "Return every session Emacs may talk to, configured or merely running.
`herdr-known-sessions' contributes the configured ones and
`herdr-available-sessions' those herdr reports running.  Designators
naming the same session appear once."
  (let ((seen (make-hash-table :test #'equal))
        (sessions nil))
    (dolist (session (append (herdr-known-sessions) (herdr-available-sessions))
                     (nreverse sessions))
      (let ((name (or (herdr-session-name session) "")))
        (unless (gethash name seen)
          (puthash name t seen)
          (push session sessions))))))

(defun herdr-session-socket (session)
  "Return the socket SESSION is served over."
  (let ((herdr-socket-path nil)
        (herdr-session session))
    (herdr-socket-file)))

(defun herdr-session-for-socket (server-key)
  "Return the session SERVER-KEY is the server of, or nil when none is.
Only a session name reaches the command line, so a terminal held by the
server it answers on has to be said the other way round before it can be
attached."
  (when server-key
    (let ((key (file-truename (expand-file-name server-key))))
      (seq-find (lambda (session)
                  (equal key (herdr-session-server-key session)))
                (herdr-all-sessions)))))

(defun herdr--session-cli (&rest args)
  "Run `herdr session ARGS --json' and return what it prints, parsed.
Signals `herdr-error' with herdr's own message when it refuses."
  (unless (executable-find herdr-executable)
    (signal 'herdr-error
            (list (format "herdr executable not found: %s" herdr-executable))))
  (with-temp-buffer
    (let ((status (apply #'call-process herdr-executable nil '(t nil) nil
                         "session" (append args '("--json")))))
      (herdr--session-cli-result args status (string-trim (buffer-string))))))

(defun herdr--session-cli-result (args status output)
  "Return OUTPUT of `herdr session ARGS --json', which exited with STATUS, parsed.
Signals `herdr-error' with herdr's own message when it refused."
  (let ((result (and (string-prefix-p "{" output) (herdr--decode output))))
    (when-let* ((err (alist-get 'error result)))
      (signal 'herdr-error (list (alist-get 'message err))))
    (unless (eq status 0)
      (signal 'herdr-error
              (list (format "herdr session %s failed: %s"
                            (car args) (if (string-empty-p output) status output)))))
    result))

(defun herdr--session-cli-async (args callback errback)
  "Run `herdr session ARGS --json' without waiting for it.
CALLBACK is called with what it prints, parsed.  ERRBACK is called with
the error instead, as `condition-case' would see it, when herdr cannot
be run, refuses, or has not finished within `herdr-request-timeout'.
The process, its stderr pipe and their buffers go on every outcome."
  (if (not (executable-find herdr-executable))
      (funcall errback (list 'herdr-error (format "herdr executable not found: %s"
                                                  herdr-executable)))
    (let ((buffer (generate-new-buffer " *herdr-session*" t))
          (errors (generate-new-buffer " *herdr-session-errors*" t))
          process timer done)
      (let ((finish
             (lambda (exited)
               (unless done
                 (setq done t)
                 (when timer (cancel-timer timer))
                 (let ((status (and exited (process-exit-status process)))
                       (output (with-current-buffer buffer
                                 (string-trim (buffer-string)))))
                   (delete-process process)
                   (when-let* ((pipe (get-buffer-process errors)))
                     (delete-process pipe))
                   (kill-buffer buffer)
                   (kill-buffer errors)
                   (if (not exited)
                       (funcall errback '(herdr-error "Timed out waiting for herdr session"))
                     (condition-case result
                         (herdr--session-cli-result args status output)
                       (error (funcall errback result))
                       (:success (funcall callback result)))))))))
        (condition-case err
            (setq process (make-process
                           :name "herdr-session"
                           :buffer buffer
                           :stderr errors
                           :command (append (list herdr-executable "session")
                                            args '("--json"))
                           :connection-type 'pipe
                           :noquery t
                           :sentinel (lambda (proc _event)
                                       (unless (process-live-p proc)
                                         (funcall finish t))))
                  timer (run-with-timer herdr-request-timeout nil finish nil))
          (error
           (when-let* ((pipe (get-buffer-process errors)))
             (delete-process pipe))
           (kill-buffer buffer)
           (kill-buffer errors)
           (funcall errback err)))))))

(defun herdr-session-list ()
  "Return the sessions herdr keeps, running or stopped, as alists.
Inside a `herdr-prefetch-rounds' run the list is a lookup of the round,
fetched without waiting."
  (alist-get 'sessions
             (if herdr--request-recording
                 (herdr--round-lookup '(herdr-session-list) 'sessions
                                      (lambda (callback errback)
                                        (herdr--session-cli-async
                                         '("list") callback errback)))
               (herdr--session-cli "list"))))

(defun herdr--session-record (name records)
  "Return the record among RECORDS for the session NAME designates, or nil."
  (let ((cli-name (or (herdr-session-name (herdr--session-designator name)) "default")))
    (seq-find (lambda (record) (equal (alist-get 'name record) cli-name)) records)))

(defun herdr-read-session (prompt &optional default predicate)
  "Read a herdr session designator with PROMPT, offering DEFAULT.
Each name is shown beside whether it runs and the socket it stands for,
since that is what tells two sessions apart.  Sessions herdr keeps but
has stopped are offered too.  PREDICATE, when given, keeps the names
whose `herdr-session-list' record it accepts, nil for a session herdr
keeps none of."
  (let* ((records (condition-case nil (herdr-session-list) (herdr-error nil)))
         (known (mapcar (lambda (session)
                          (pcase session
                            ((or 'nil 'shared) "shared")
                            ('emacs "emacs")
                            (name name)))
                        (herdr-all-sessions)))
         (kept (mapcar (lambda (record)
                         (let ((name (alist-get 'name record)))
                           (if (equal name "default") "shared" name)))
                       records))
         (default (pcase default
                    ((or 'nil 'shared) "shared")
                    ('emacs "emacs")
                    (name name)))
         (names (delete-dups (append known kept (list "shared" "emacs"))))
         (names (if predicate
                    (cl-remove-if-not
                     (lambda (name)
                       (funcall predicate (herdr--session-record name records)))
                     names)
                  names))
         (default (and (member default names) default))
         (width (apply #'max 0 (mapcar #'string-width names)))
         (annotation
          (lambda (name)
            (let ((record (herdr--session-record name records)))
              (concat (make-string (max 1 (- (+ width 2) (string-width name))) ?\s)
                      (format "%-8s " (cond ((null record) "new")
                                            ((alist-get 'running record) "running")
                                            (t "stopped")))
                      (abbreviate-file-name
                       (herdr-session-socket (herdr--session-designator name)))))))
         (table (lambda (string predicate action)
                  (if (eq action 'metadata)
                      `(metadata (category . herdr-session)
                                 (annotation-function . ,annotation)
                                 (display-sort-function . identity)
                                 (cycle-sort-function . identity))
                    (complete-with-action action names string predicate)))))
    (herdr--session-designator
     (completing-read (format-prompt prompt default) table
                      nil nil nil nil default))))

;;;###autoload
(defun herdr-assign-project-session (session &optional root no-save)
  "Route the project at ROOT to herdr SESSION.
ROOT defaults to the current project.  The assignment is written to
`herdr-state-file' unless NO-SAVE is non-nil, which a prefix argument
asks for.  Projects nothing was assigned to take their session from
`herdr-session-alist' and `herdr-session'."
  (interactive
   (let ((root (or (funcall herdr-project-root-function) default-directory)))
     (list (herdr-read-session (format "Session for %s" (abbreviate-file-name root))
                               (herdr-session-for root))
           root
           current-prefix-arg)))
  (let ((root (or root (funcall herdr-project-root-function) default-directory)))
    (herdr-assign-project root session no-save)
    (message "%s runs in the %s herdr session%s"
             (abbreviate-file-name root)
             (or (herdr-session-name session) "shared")
             (if no-save " for now" ""))
    session))

;;;; Session lifecycle

(defvar herdr-session-change-hook nil
  "Hook run after Emacs starts, stops or deletes a herdr session.")

(defun herdr--session-label (session)
  "Return the name herdr gives SESSION."
  (or (herdr-session-name session) "default"))

;;;###autoload
(defun herdr-session-start (session &optional directory)
  "Start the herdr server of SESSION, creating the session when herdr has none.
The server is detached from Emacs, as `herdr-start-server' starts it,
and runs in DIRECTORY, the home directory unless a prefix argument
asks for another."
  (interactive
   (list (herdr-read-session "Start herdr session"
                             nil (lambda (record)
                                   (not (alist-get 'running record))))
         (when current-prefix-arg
           (read-directory-name "Run herdr server in: " "~/" nil t))))
  (when (and (stringp session) (string-blank-p session))
    (user-error "A herdr session needs a name"))
  (herdr-with-session session
    (cond
     ((herdr-available-p)
      (message "herdr session %s is already running" (herdr--session-label session)))
     ((condition-case err
          (herdr-start-server directory)
        (herdr-error (user-error "%s" (error-message-string err))))
      (run-hooks 'herdr-session-change-hook)
      (message "Started herdr session %s" (herdr--session-label session)))
     (t (user-error "Herdr session %s did not answer within %ss"
                    (herdr--session-label session) herdr-server-start-timeout))))
  session)

;;;###autoload
(defun herdr-session-attach (session)
  "Attach herdr's own client to SESSION in an Emacs terminal buffer.
The client shows the whole session as herdr draws it, starting the
session when it is stopped.  A buffer already running the client is
shown again rather than started twice."
  (interactive (list (herdr-read-session "Attach herdr session")))
  (let* ((name (herdr--session-label session))
         (buffer (get-buffer-create (format "*herdr session: %s*" name))))
    (unless (get-buffer-process buffer)
      (setq buffer (herdr--terminal-exec buffer herdr-executable
                                         (list "--session" name)))
      (run-hooks 'herdr-session-change-hook))
    (pop-to-buffer buffer)
    buffer))

;;;###autoload
(defun herdr-session-attach-all (session)
  "Attach herdr's client to SESSION and every agent of it as a buffer.
`herdr-attach-session' attaches the agents, `herdr-session-attach' the
client, which ends up shown."
  (interactive (list (herdr-read-session "Attach herdr session and its agents")))
  (herdr-attach-session session)
  (herdr-session-attach session))

;;;###autoload
(defun herdr-session-stop (session)
  "Stop the herdr server of SESSION, ending every pane it runs.
herdr keeps the session, so `herdr-session-start' brings it back."
  (interactive
   (list (herdr-read-session "Stop herdr session" nil
                             (lambda (record) (alist-get 'running record)))))
  (let ((name (herdr--session-label session)))
    (when (or (not (called-interactively-p 'any))
              (yes-or-no-p (format "Stop herdr session %s and every pane in it? " name)))
      (condition-case err
          (herdr--session-cli "stop" name)
        (herdr-error (user-error "%s" (error-message-string err))))
      (run-hooks 'herdr-session-change-hook))))

;;;###autoload
(defun herdr-session-cold-restart (session directory)
  "Stop SESSION's herdr server and start a fresh one in DIRECTORY.
Unlike `herdr-restart-server', no pane survives: the new server shares
nothing with the old one, its working directory and environment
included."
  (interactive
   (list (herdr-read-session "Cold-restart herdr session" herdr-session
                             (lambda (record) (alist-get 'running record)))
         (read-directory-name "Run herdr server in: " "~/" nil t)))
  (let ((name (herdr--session-label session)))
    (when (or (not (called-interactively-p 'any))
              (yes-or-no-p (format "Stop herdr session %s and every pane in it? " name)))
      (herdr-session-stop session)
      (herdr-with-session session
        (let ((deadline (+ (float-time) herdr-server-start-timeout)))
          (while (and (< (float-time) deadline) (herdr-available-p))
            (sleep-for 0.1))))
      (herdr-session-start session directory))))

;;;###autoload
(defun herdr-session-delete (session)
  "Delete the stopped herdr SESSION and everything herdr kept for it."
  (interactive
   (list (herdr-read-session "Delete herdr session" nil
                             (lambda (record)
                               (and record (not (alist-get 'running record)))))))
  (let ((name (herdr--session-label session)))
    (when (or (not (called-interactively-p 'any))
              (yes-or-no-p (format "Delete herdr session %s for good? " name)))
      (condition-case err
          (herdr--session-cli "delete" name)
        (herdr-error (user-error "%s" (error-message-string err))))
      (run-hooks 'herdr-session-change-hook))))

(provide 'herdr)
;;; herdr.el ends here
