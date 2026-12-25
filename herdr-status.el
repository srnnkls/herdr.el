;;; herdr-status.el --- Herdr status dashboard -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; A Magit-style dashboard over the terminals of the herdr-core server.
;; Sections collapse, the agent list filters, and each agent expands into
;; the metadata herdr and its adapters report for it.
;;
;;   M-x herdr-status
;;   M-x herdr-project-status
;;   M-x herdr-workspace-status
;;
;; `herdr-status-predicates' is the filter extension point.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'eieio)
(require 'magit-section)
(require 'transient)
(require 'herdr-agent)
(require 'herdr-herd)
(require 'herdr-usage)

;;;; Appearance

(defgroup herdr-status nil
  "The herdr status dashboard."
  :group 'herdr)

(defface herdr-status-label
  '((t :inherit font-lock-function-name-face))
  "Face for an agent's name in the dashboard."
  :group 'herdr-status)

(defface herdr-status-label-quiet
  '((t :inherit default))
  "Face for the name of an entry Emacs has no buffer for."
  :group 'herdr-status)

(defface herdr-status-label-foreground
  '((((class color) (min-colors 88) (background dark)) :foreground "#e5c07b")
    (t :inherit warning))
  "Face for the name of the foreground agent."
  :group 'herdr-status)

(defface herdr-status-foreground-row
  '((((class color) (min-colors 88) (background light)) :background "#e7e7e7" :extend t)
    (((class color) (min-colors 88) (background dark)) :background "#343942" :extend t)
    (t :inherit hl-line :extend t))
  "Face shading the row of the foreground agent.
`herdr-status-shade-foreground-row' turns it off."
  :group 'herdr-status)

(defface herdr-status-path
  '((t :inherit font-lock-comment-face))
  "Face for a directory in the dashboard."
  :group 'herdr-status)

(defface herdr-status-meta
  '((t :inherit shadow))
  "Face for the pane, workspace, and separators trailing a row."
  :group 'herdr-status)

(defface herdr-status-preview-status
  '((t :inherit (italic shadow)))
  "Face for the harness status line heading a preview."
  :group 'herdr-status)

(defface herdr-status-detail-key
  '((t :inherit font-lock-constant-face))
  "Face for a field name in an expanded agent."
  :group 'herdr-status)

(defface herdr-status-active-filter
  '((t :inherit font-lock-keyword-face))
  "Face for the active filters shown in the agents heading."
  :group 'herdr-status)

(defface herdr-status-attached
  '((t :inherit herdr-status-label))
  "Face for the marker on an entry Emacs has a buffer for."
  :group 'herdr-status)

(defface herdr-status-state-idle
  '((t :inherit success))
  "Face for an agent waiting for work."
  :group 'herdr-status)

(defface herdr-status-state-working
  '((((class color) (min-colors 88) (background light)) :foreground "#e8973a")
    (((class color) (min-colors 88) (background dark)) :foreground "#f5a04a")
    (t :inherit warning))
  "Face for an agent that is working.
A theme's `warning' is often the dull yellow of a compiler note, which
reads as brown beside the other states, so the colour is its own."
  :group 'herdr-status)

(defface herdr-status-state-blocked
  '((t :inherit error))
  "Face for an agent waiting on the user."
  :group 'herdr-status)

(defface herdr-status-state-done
  '((((class color) (min-colors 88)) :foreground "#5b9dd9")
    (t :inherit link))
  "Face for an agent that finished."
  :group 'herdr-status)

(defface herdr-status-state-unknown
  '((t :inherit shadow))
  "Face for an agent state herdr did not report."
  :group 'herdr-status)

(defface herdr-status-harness-claude
  '((((class color) (min-colors 88)) :foreground "#d97757")
    (t :inherit warning))
  "Face for the mark drawn beside a Claude Code agent."
  :group 'herdr-status)

(defface herdr-status-harness-omp
  '((((class color) (min-colors 88)) :foreground "#a78bfa")
    (t :inherit font-lock-constant-face))
  "Face for the mark drawn beside an Oh My Pi agent."
  :group 'herdr-status)

(defface herdr-status-harness-codex
  '((((class color) (min-colors 88) (background dark)) :foreground "#ededed")
    (((class color) (min-colors 88) (background light)) :foreground "#3c3c3c")
    (t :inherit default))
  "Face for the mark drawn beside a Codex agent."
  :group 'herdr-status)

(defface herdr-status-nerd-glyph
  '((t))
  "Face lending every Nerd Font glyph its size, over its own colour.
A patched glyph may be drawn larger than the text around it; a :height
below 1.0 takes it down to sit with the text.  A line is as tall as the
tallest glyph on it, and nothing shrinks it again, so a glyph scaled
past 1.0 spreads the whole list."
  :group 'herdr-status)

(defcustom herdr-status-nerd-font nil
  "Whether a glyph may be drawn from a Nerd Font.
nil, the default, draws only the Unicode shapes, which need no patched
font.  `auto' draws a Nerd Font glyph on a graphical frame and leaves a
terminal the Unicode shape behind it; set it only with a patched font
installed, since Emacs answers that a Private Use Area character is
displayable whether or not a font holds it, and a frame without one
draws tofu.  t asks for the glyph on any display."
  :type '(choice (const :tag "Where a font covers it" auto)
                 (const :tag "Always" t)
                 (const :tag "Never" nil))
  :group 'herdr-status)

(defcustom herdr-status-harness-marks
  '(("claude" ("\uec82" "✳") . herdr-status-harness-claude)
    ("codex" ("\uec81" "⌬") . herdr-status-harness-codex)
    ("omp" ("\U000F03FF" "\ue22c" "π") . herdr-status-harness-omp))
  "Marks drawn before an agent's harness, keyed by that harness.
Each entry gives the glyph and the face it is drawn in.  A harness
without one is drawn blank, so harness names stay in the same column
either way,
and a glyph wider than one column pushes them out of it.

A glyph may be a list of candidates in order of preference, of which the
first the display can show is drawn: the vendor logos
\\='nf-cod-claude\\=', \\='nf-cod-openai\\=' and \\='nf-md-pi\\=' come
first and the Unicode marks behind them, and `herdr-status-nerd-font'
says whether the logos are considered at all."
  :type '(alist :key-type string
                :value-type (cons (choice (string :tag "Glyph")
                                          (repeat (string :tag "Candidate")))
                                  (face :tag "Face")))
  :group 'herdr-status)

(defcustom herdr-status-state-faces
  '(("idle" . herdr-status-state-idle)
    ("working" . herdr-status-state-working)
    ("blocked" . herdr-status-state-blocked)
    ("done" . herdr-status-state-done))
  "Faces keyed by the agent state herdr reports.
A state without an entry falls back to `herdr-status-state-unknown', so
a state herdr gains later still renders."
  :type '(alist :key-type string :value-type face)
  :group 'herdr-status)

(defcustom herdr-status-state-glyph "●"
  "String standing for an agent's state.
Drawn in the state's own face, so the glyph carries the state on rows
that show no other mark of it.  A list gives candidates in order of
preference, of which the first the display can show is drawn."
  :type '(choice (string :tag "Glyph") (repeat (string :tag "Candidate")))
  :group 'herdr-status)

(defcustom herdr-status-field-glyphs
  '((terminal "\uea85" "▣" "#")
    (project "\uea62" "◫" "")
    (branch "\uf126" "\ue0a0" "⎇" "@")
    (model "\U000F035B" "◆" "*")
    (effort "\U000F140B" "⚡" "~")
    (context "\U000F1278" "◔" "%")
    (updated "\U000F0150" "◷" "")
    (directory "\uea83" "/" ""))
  "Glyphs leading the fields that trail a row, keyed by field.
Each entry lists candidates in order of preference and the first one the
display can show is drawn, so a font without the Nerd Font glyphs falls
back to the Unicode ones and a terminal without any of them to `@'.  An
empty candidate draws the field bare, and `herdr-status-nerd-font' says
whether the Nerd Font candidates are considered at all."
  :type '(alist :key-type symbol :value-type (repeat string))
  :group 'herdr-status)

(defcustom herdr-status-context-glyphs
  '(("\U000F0130" "○" "%") ("\U000F0A9E" "◔" "%") ("\U000F0A9F" "◔" "%")
    ("\U000F0AA0" "◑" "%") ("\U000F0AA1" "◑" "%") ("\U000F0AA2" "◑" "%")
    ("\U000F0AA3" "◕" "%") ("\U000F0AA4" "◕" "%") ("\U000F0AA5" "●" "%"))
  "Glyphs leading the context field, from an empty window to a full one.
The share an agent holds picks the step nearest it, so the glyph fills
as the window does; the last step stands for a full window alone.
Each step lists candidates the way `herdr-status-field-glyphs' does,
and a context whose share cannot be read takes the glyph that option
gives the field."
  :type '(repeat (repeat string))
  :group 'herdr-status)

(defcustom herdr-status-column-widths '((project . 20) (branch . 20))
  "How many columns a field may take before it is cut short, keyed by field.
A field named here is cut to that width and carries what was cut in the
echo area as point crosses it; a field left out takes the widest value
its rows carry.  `herdr-status-name-width' rules the name, which is
measured against the window rather than against its own rows."
  :type '(alist :key-type symbol
                :value-type (choice (const :tag "Whole" nil) natnum))
  :group 'herdr-status)

(defcustom herdr-status-state-glyphs '(("idle" . "○"))
  "Glyphs replacing `herdr-status-state-glyph', keyed by agent state.
An agent waiting for work is drawn hollow; a state without an entry here
takes the solid bullet in its own colour.  A value takes the same
candidates `herdr-status-state-glyph' does."
  :type '(alist :key-type string
                :value-type (choice (string :tag "Glyph")
                                    (repeat (string :tag "Candidate"))))
  :group 'herdr-status)

(defcustom herdr-status-name-width nil
  "How many columns the name may take before it is cut short.
An agent named after the prompt it was given runs long enough to push
the columns after it off the line.  Nil gives the name a third of the
window instead, so a narrow one keeps what follows in view."
  :type '(choice (const :tag "A third of the window" nil) natnum)
  :group 'herdr-status)

(defcustom herdr-status-preview-spacing 3
  "Pixels of air above a preview.
The space is asked of the preview's first line as a total height, the
only form that adds room above a line.  A collapsed row keeps a little
of it.  Terminal frames measure in whole lines and draw none of it."
  :type 'natnum
  :group 'herdr-status)

(defcustom herdr-status-show-details nil
  "Whether an expanded agent shows its metadata under its preview.
`herdr-status-toggle-details' turns it on and off for one dashboard."
  :type 'boolean
  :group 'herdr-status)

(defcustom herdr-status-preview-markdown t
  "Whether a preview is drawn through a markdown renderer where there is one.
`memex-markdown-render' is the renderer looked for, and a machine
without memex draws the harness's own lines as they came."
  :type 'boolean
  :group 'herdr-status)

(defcustom herdr-status-preview-status-regexp
  "\\`[[:space:]]*[✻✽✢·✳]\\|\\`[[:space:]]*\\(?:Thought\\|Worked\\|Ran\\) for "
  "Regexp matching the lines a harness prints about itself.
They report how long the agent has been at it rather than saying
anything, so they are drawn in `herdr-status-preview-status'."
  :type 'regexp
  :group 'herdr-status)

(defcustom herdr-status-preview-rule "┃"
  "String drawn down the left of a preview, in its agent's own colour."
  :type 'string
  :group 'herdr-status)

(defcustom herdr-status-shade-foreground-row t
  "Non-nil shades the foreground agent's row in `herdr-status-foreground-row'."
  :type 'boolean
  :group 'herdr-status)

(defcustom herdr-status-attached-glyph "•"
  "String marking an agent or pane Emacs has a buffer for.
Rows without a buffer are blank there, so it should be one column wide.
Nil draws no marker column at all, leaving `herdr-status-label' and
`herdr-status-label-quiet' to say which rows Emacs holds a buffer for."
  :type '(choice (const :tag "None, the name's own colour says it" nil)
                 (string :tag "Glyph"))
  :group 'herdr-status)

(defcustom herdr-status-visibility-indicators nil
  "How the dashboard says a section can be expanded or collapsed.
Nil leaves `magit-section-visibility-indicators' as it is, which is
magit's fringe bitmaps and its terminal ellipsis.  Any other value is
bound in the dashboard's buffer instead; its two elements cover
graphical and terminal frames, and a pair of characters such as
\\='((?▸ . ?▾) (?▸ . ?▾)) draws arrows in the left margin."
  :type 'sexp
  :group 'herdr-status)

(defcustom herdr-status-left-fringe-width 13
  "Width in pixels of the dashboard's left fringe on a graphical frame.
The collapse arrows `magit-section-visibility-indicators' draws are eight
pixels wide, so a wider fringe is what separates them from the headings.
Nil keeps the frame's own width."
  :type '(choice (const :tag "Frame default" nil) integer)
  :group 'herdr-status)

(defcustom herdr-status-buffer-name "*herdr-status*"
  "Name of the dashboard buffer."
  :type 'string
  :group 'herdr-status)

(defun herdr-status-default-buffer-name ()
  "Return `herdr-status-buffer-name', one dashboard for the whole Emacs."
  herdr-status-buffer-name)

(defun herdr-status-workspace-buffer-name ()
  "Return a dashboard name belonging to the current editor workspace.
Scope, filters, order and grouping are each local to their dashboard's
buffer, so a workspace with a dashboard of its own keeps its own."
  (if-let* ((label (herdr-current-workspace-label)))
      (format "%s: %s*"
              (string-remove-suffix "*" herdr-status-buffer-name) label)
    herdr-status-buffer-name))

(defcustom herdr-status-buffer-name-function #'herdr-status-default-buffer-name
  "Function answering with the dashboard buffer a command should show.
`herdr-status-workspace-buffer-name' gives every editor workspace a
dashboard of its own, which is one fetch per dashboard per refresh."
  :type '(choice (const :tag "One dashboard" herdr-status-default-buffer-name)
                 (const :tag "One per editor workspace"
                        herdr-status-workspace-buffer-name)
                 function)
  :group 'herdr-status)

(defcustom herdr-status-display-action
  '((display-buffer-reuse-window display-buffer-same-window))
  "How `herdr-status' displays the dashboard.
The value is a `display-buffer' action, bound as
`display-buffer-overriding-action' so a popup framework's
`display-buffer-alist' rules do not divert the dashboard into a side
window.  The default claims the selected window, the way `magit-status'
does.  Set it to nil to let those rules decide."
  :type 'sexp
  :group 'herdr-status)

(defcustom herdr-status-preview-lines 16
  "How many lines of an agent's recent output an expanded row shows.
Zero shows none, and asks herdr for nothing."
  :type 'integer
  :group 'herdr-status)

(defcustom herdr-status-preview-read-lines 160
  "How many lines the dashboard reads to find `herdr-status-preview-lines'.
The chrome a harness draws around its output is discarded first, so this
is larger than the number of lines shown."
  :type 'integer
  :group 'herdr-status)

(defcustom herdr-status-preview-ignore-regexps
  '("\\`[[:space:]]*[─━═╌—-]\\{4,\\}"
    "\\`[[:space:]]*[❯›>$][[:space:]]*\\'"
    "\\`[[:space:]]*›[[:space:]]+\\(?:Ask\\|Send\\)"
    "-- \\(?:INSERT\\|NORMAL\\|VISUAL\\) --"
    "⏵⏵"
    "[0-9]+/[0-9]+ ([0-9]+%)"
    "\\`[[:space:]]*[⏺•*][[:space:]]+[A-Z][[:alnum:]_-]*("
    "\\`[[:space:]]*•[[:space:]]+Ran\\b"
    "\\`[[:space:]]*[⎿└├│][[:space:]]"
    "[─━═╌—]\\{8,\\}"
    "\\`[[:space:]]*[^ ]+ \\(?:minimal\\|low\\|medium\\|high\\) · ")
  "Lines a preview drops before taking its last few.
Each element is a regexp matched against one line of the agent's recent
output.  The defaults drop blank lines, rules, an empty prompt, the
status bar a terminal harness paints, and the calls a harness makes
along with what they answered, so what is left is what was said."
  :type '(repeat regexp)
  :group 'herdr-status)

(defcustom herdr-status-auto-refresh t
  "Whether herdr lifecycle events redraw a live dashboard."
  :type 'boolean
  :group 'herdr-status)

(defcustom herdr-status-preview-ttl 5
  "Seconds a preview stays good before the pane is read again.
Every read is a request, so a dashboard redrawn on every lifecycle event
would otherwise ask each visible pane what it says several times a
second."
  :type 'number
  :group 'herdr-status)

(defcustom herdr-status-refresh-delay 0.4
  "Seconds of idle time before an event-driven redraw runs.
A burst of events collapses into one redraw."
  :type 'number
  :group 'herdr-status)

(defcustom herdr-status-input-settle 1.0
  "Seconds without input before a background redraw may run.
A redraw blocks Emacs on herdr, so one landing in a pause between two
keystrokes stalls the typing; this keeps it until the user has stopped."
  :type 'number
  :group 'herdr-status)

;;;; State

(defvar-local herdr-status--entries nil
  "Terminal entries in the dashboard's scope at the last refresh.")

(defvar-local herdr-status--terminals nil
  "Terminals running no agent in the dashboard's scope at the last refresh.")

(defvar-local herdr-status--unreachable nil
  "The error the last refresh read the core with, or nil when it answered.")

(defvar-local herdr-status--project-root nil
  "Project root limiting this dashboard, or nil for all projects.")

(defvar-local herdr-status--workspace nil
  "Workspace label limiting this dashboard, or nil for every workspace.
A terminal is in the workspace its `ws' label names.")

(defvar-local herdr-status--filters nil
  "Active filters, each a cons of a name and a predicate.")

(defvar-local herdr-status--field-filters nil
  "Active field filters, each a field and the values it keeps.
The fields are those of `herdr-status-groups'.")

(defvar-local herdr-status--details nil
  "Adapter status alists already fetched since the last refresh.")

(defvar-local herdr-status--previews nil
  "Output previews already fetched since the last refresh.")

(defvar-local herdr-status--visibility nil
  "Whether each section of this dashboard was hidden, by where it stood.
A redraw draws every section anew, so this is what carries one opened
or closed across the refresh an agent event triggers.")

(defvar herdr-status--timer nil
  "Idle timer coalescing event-driven redraws.")

(defvar herdr-status--urgent nil
  "Non-nil while the pending redraw answers a lifecycle event.")

(defvar herdr-status-redraw-inhibit-functions nil
  "Functions called with no arguments in a dashboard about to be redrawn.
A redraw erases the buffer and draws it again, which strands anything
holding markers or overlays into the rows it replaces — a field read
over a row, a reader laid across it.  Whatever holds the buffer that way
answers non-nil here while it does, and the redraw is put off and tried
again until every function answers nil.")

(defvar herdr-status--deferred-timer nil
  "Timer retrying the redraws that an inhibitor put off.")

(defvar-local herdr-status--deferred nil
  "How a redraw this buffer put off is to be run once it can be.
`cached' redraws from the records the waiting redraw had, `fetch' asks
herdr again, as the redraw that waited would have; a fetch waiting
outlives a cached redraw deferred after it.")

(defvar-local herdr-status--rounds nil
  "The `herdr-prefetch-rounds' handle of the current automatic refresh.
Its marks of reads herdr did not answer hold until the next automatic
refresh starts.")

;;;; Collection

(defun herdr-status--collect-entries ()
  "Return every terminal entry, recording whether the core answered."
  (let ((herdr--session-read-functions
         (list (lambda (_core error)
                 (setq herdr-status--unreachable
                       (and error (error-message-string error)))))))
    (condition-case nil
        (herdr-sessions)
      (herdr-error nil))))

(defun herdr-status--collect-terminals ()
  "Return the core's terminals running no agent, as entries.
A core that cannot be read answers none."
  (condition-case nil
      (let ((server (herdr-server-key)))
        (mapcar (lambda (terminal)
                  (cons (cons 'server_key server) (herdr--terminal-entry terminal)))
                (cl-remove-if #'herdr--terminal-agent-p (herdr-terminals))))
    (herdr-error nil)))

(defun herdr-status--agents (entries)
  "Return the ENTRIES that are running an agent."
  (cl-remove-if-not (lambda (entry) (alist-get 'agent entry)) entries))

;;;; Choice menus

(defvar herdr-status-groups)

(cl-defstruct (herdr-status--choices (:constructor herdr-status--choices-make)
                                     (:copier nil))
  "The menu `herdr-status-choose' opened, and what it holds so far."
  groups pending ordered commit)

(cl-defun herdr-status-choose (groups pending commit &key ordered)
  "Open a menu over the items of GROUPS and pass what is chosen to COMMIT.
GROUPS is a list of (HEADING . ITEMS).  An item is a name, a string or a
symbol, which its key turns on and off, or (NAME . READ), whose key
calls READ with NAME's value so far and holds what it answers, nil
turning NAME off.  PENDING is the alist of (NAME . VALUE) chosen to
start with, a toggled item's value being t.  The menu stays open while
keys change the choice; RET calls COMMIT with the alist in the order the
names were chosen, and quitting drops it.  With ORDERED,
the first group's chosen items show their place in that order."
  (transient-setup 'herdr-status-choice-menu nil nil
                   :scope (herdr-status--choices-make
                           :groups groups :pending (copy-alist pending)
                           :ordered ordered :commit commit)))

(defun herdr-status--choices ()
  "Return the choice the open menu holds."
  (transient-scope 'herdr-status-choice-menu))

(defun herdr-status--choice-name (item)
  "Return ITEM's name."
  (if (consp item) (car item) item))

(defun herdr-status--choice-keys (names)
  "Return a key for each of NAMES, the first letter of its name still free."
  (let (taken)
    (mapcar (lambda (name)
              (let* ((free (lambda (char) (not (memq char taken))))
                     (key (or (seq-find free (downcase (format "%s" name)))
                              (seq-find free "abcdefghijklmnopqrstuvwxyz")
                              (seq-find free "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))))
                (push key taken)
                (char-to-string key)))
            names)))

(defun herdr-status--choice-toggle (item)
  "Turn ITEM on or off in the open menu, reading its value where it has one."
  (let* ((choices (herdr-status--choices))
         (name (herdr-status--choice-name item))
         (pending (herdr-status--choices-pending choices))
         (cell (assoc name pending))
         (value (if (consp item)
                    (funcall (cdr item) name (cdr cell))
                  (not cell))))
    (setf (herdr-status--choices-pending choices)
          (cond ((not value) (remove cell pending))
                (cell (setcdr cell value) pending)
                (t (append pending (list (cons name value))))))))

(defun herdr-status--choice-description (item ordered)
  "Return ITEM's label, lit while chosen, led by its place when ORDERED."
  (let* ((name (herdr-status--choice-name item))
         (pending (herdr-status--choices-pending (herdr-status--choices)))
         (cell (assoc name pending)))
    (concat (and ordered
                 (if cell (format "%d " (1+ (seq-position pending cell))) "  "))
            (propertize (format "%s" name)
                        'face (if cell 'transient-value 'transient-inactive-value))
            (and cell (consp (cdr cell))
                 (propertize (concat " " (string-join (cdr cell) ","))
                             'face 'transient-value)))))

(defun herdr-status--choice-keyed (choices)
  "Return every item of CHOICES with its key, as (KEY ITEM GROUP-INDEX)."
  (let* ((groups (herdr-status--choices-groups choices))
         (items (seq-mapcat
                 (lambda (group)
                   (mapcar (lambda (item)
                             (list item (seq-position groups group)))
                           (cdr group)))
                 groups)))
    (seq-mapn #'cons
              (herdr-status--choice-keys
               (mapcar (lambda (item) (herdr-status--choice-name (car item))) items))
              items)))

(defun herdr-status--choice-suffixes (index)
  "Return the suffixes of the open menu's group at INDEX."
  (let ((choices (herdr-status--choices)))
    (transient-parse-suffixes
     'herdr-status-choice-menu
     (delq nil
           (mapcar
            (pcase-lambda (`(,key ,item ,group))
              (when (eq group index)
                (let ((ordered (and (eq index 0)
                                    (herdr-status--choices-ordered choices))))
                  (list key
                        (lambda () (interactive) (herdr-status--choice-toggle item))
                        :description
                        (lambda () (herdr-status--choice-description item ordered))
                        :transient t))))
            (herdr-status--choice-keyed choices))))))

(defun herdr-status--choice-heading (index)
  "Return the heading of the open menu's group at INDEX, or nil."
  (car (nth index (herdr-status--choices-groups (herdr-status--choices)))))

(defun herdr-status--choice-first-heading ()
  "Return the heading of the open menu's first group."
  (herdr-status--choice-heading 0))

(defun herdr-status--choice-second-heading ()
  "Return the heading of the open menu's second group, or nil."
  (herdr-status--choice-heading 1))

(defun herdr-status--choice-first-suffixes (_)
  "Return the suffixes of the open menu's first group."
  (herdr-status--choice-suffixes 0))

(defun herdr-status--choice-second-suffixes (_)
  "Return the suffixes of the open menu's second group."
  (herdr-status--choice-suffixes 1))

(defun herdr-status-choice-apply ()
  "Pass what the open menu holds to its commit function."
  (interactive)
  (let ((choices (herdr-status--choices)))
    (funcall (herdr-status--choices-commit choices)
             (herdr-status--choices-pending choices))))

(defun herdr-status-choice-clear ()
  "Turn every item of the open menu off."
  (interactive)
  (setf (herdr-status--choices-pending (herdr-status--choices)) nil))

(transient-define-prefix herdr-status-choice-menu ()
  "Change a choice key by key and apply it once it is made."
  [[:class transient-column
           :description herdr-status--choice-first-heading
           :setup-children herdr-status--choice-first-suffixes]
   [:class transient-column
           :if herdr-status--choice-second-heading
           :description herdr-status--choice-second-heading
           :setup-children herdr-status--choice-second-suffixes]]
  [:class transient-row
          ("RET" "apply" herdr-status-choice-apply)
          ("DEL" "none" herdr-status-choice-clear :transient t)])

;;;; Filters

(defun herdr-status--field-values (field entries)
  "Return the values of FIELD of `herdr-status-groups' ENTRIES hold."
  (let ((key (alist-get field herdr-status-groups nil nil #'equal)))
    (delete-dups (delq nil (mapcar (lambda (entry)
                                     (when-let* ((value (funcall key entry)))
                                       (format "%s" value)))
                                   entries)))))

(defun herdr-status--read-field-values (field current)
  "Read the values of FIELD to keep, CURRENT the ones kept so far.
The values offered are those the section at point shows, so filtering
from inside a herd offers that herd's harnesses and states rather than
every one the dashboard holds."
  (completing-read-multiple
   (format "%s: " field)
   (herdr-status--field-values field (herdr-status--entries-in-scope))
   nil nil (and current (string-join current ","))))

(defun herdr-status--field-filter-p (filter entry)
  "Return whether ENTRY holds one of the values FILTER keeps.
FILTER is a field of `herdr-status-groups' and the values it keeps."
  (when-let* ((key (alist-get (car filter) herdr-status-groups nil nil #'equal))
              (value (funcall key entry)))
    (member (format "%s" value) (cdr filter))))

(defun herdr-status--project-root (directory)
  "Return DIRECTORY's project root, or nil when it cannot be read.
A repository is one project however many checkouts of it are open, so a
linked worktree answers with the checkout it was made from and scoping
to a project takes its worktrees along.  Outside a repository the
project is whatever `herdr-project-root-function' says.  An agent left
in a directory Emacs may not open - one moved to the trash, say -
answers for no project rather than taking the dashboard down."
  (when directory
    (condition-case nil
        (or (herdr-repository-root directory)
            (funcall herdr-project-root-function directory))
      (file-error nil))))

(defun herdr-status--project-predicate (&optional root)
  "Return a predicate keeping entries in ROOT, defaulting to this project."
  (let ((root (or root (herdr-status--project-root default-directory))))
    (unless root
      (user-error "No project for %s" (abbreviate-file-name default-directory)))
    (lambda (entry)
      (when-let* ((cwd (herdr-entry-directory entry))
                  (entry-root (herdr-status--project-root cwd)))
        (herdr--same-directory-p root entry-root)))))

(defun herdr-status--workspace-predicate (&optional label)
  "Return a predicate keeping terminals in the workspace labelled LABEL.
LABEL defaults to the current editor workspace's; a terminal is in the
workspace its `ws' label names."
  (let ((label (or label (herdr-current-workspace-label))))
    (lambda (entry)
      (equal label (alist-get 'workspace_id entry)))))

(defun herdr-status--scope-predicate ()
  "Return the predicate keeping what this dashboard's scope holds, or nil.
A workspace dashboard keeps the terminals labelled with its workspace,
a project dashboard those working in its project."
  (cond (herdr-status--workspace
         (herdr-status--workspace-predicate herdr-status--workspace))
        (herdr-status--project-root
         (herdr-status--project-predicate herdr-status--project-root))))

(defvar herdr-status-predicates
  `((project . ,#'herdr-status--project-predicate)
    (workspace . ,#'herdr-status--workspace-predicate)
    (attached . ,(lambda () (lambda (entry) (herdr--entry-buffer entry)))))
  "Named filters the dashboard offers.
Each element maps a symbol to a function of no arguments.  That function
may prompt and returns a predicate of one terminal entry, or nil to add
no filter.  Adding an element makes a custom filter available to
`herdr-status-add-filter' and the filter menu.")

(defun herdr-status--push-filter (name)
  "Build the filter registered as NAME and apply it."
  (let ((constructor (alist-get name herdr-status-predicates)))
    (unless constructor
      (user-error "No herdr status predicate named %s" name))
    (when-let* ((predicate (funcall constructor)))
      (setq herdr-status--filters
            (cons (cons name predicate)
                  (assq-delete-all name herdr-status--filters)))
      (herdr-status-refresh))))

(defcustom herdr-status-sorts
  '(("state" . herdr-status--state-key)
    ("name" . herdr-status--label-key)
    ("harness" . herdr-status--harness-key)
    ("terminal" . herdr-status--terminal-key)
    ("model" . herdr-status--model-key)
    ("context" . herdr-status--context-key)
    ("updated" . herdr-status--updated-key)
    ("directory" . herdr-status--directory-key))
  "Keys the agent list can be ordered by, named after the column they read.
Each value is a function of one entry answering with the string it sorts
under.  `herdr-status-sort-by' offers these names."
  :type '(alist :key-type string :value-type function)
  :group 'herdr-status)

(defvar-local herdr-status--sort nil
  "The columns the agent list is ordered by, and whether that is reversed.
A cons of the names in `herdr-status-sorts', the later ones ordering what
the earlier leave tied, and the reversal.  Nil leaves the order herdr
reports the agents in.")

(defun herdr-status--project-group (entry)
  "Return the name of the project ENTRY works in."
  (when-let* ((cwd (herdr-entry-directory entry))
              (root (herdr-status--project-root cwd)))
    (file-name-nondirectory (directory-file-name root))))

(defcustom herdr-status-groups
  '(("project" . herdr-status--project-group)
    ("directory" . herdr-status--directory-key)
    ("workspace" . herdr-status-column-workspace)
    ("harness" . herdr-status--harness-key)
    ("model" . herdr-status--model)
    ("state" . herdr-status--state))
  "Units the agent list can be grouped by, named after what they group by.
Each value is a function of one entry answering with the group it belongs
in.  An entry the function answers nil for is grouped under `none'.
`herdr-status-group-by' offers these names, and the filter menu filters
by each of them."
  :type '(alist :key-type string :value-type function)
  :group 'herdr-status)

(defvar-local herdr-status--group-unit nil
  "The unit the agent list groups by, or nil for the first one offered.")

(defvar-local herdr-status--grouping nil
  "Whether the agent list is drawn in groups rather than as one list.")

(defun herdr-status-group-unit ()
  "Return the unit the agent list groups by."
  (or herdr-status--group-unit (car (car herdr-status-groups))))

(defun herdr-status--grouped (entries)
  "Return ENTRIES as an alist of group and members, in the order met."
  (let ((key (alist-get (herdr-status-group-unit) herdr-status-groups
                        nil nil #'equal))
        (groups nil))
    (dolist (entry entries)
      (let* ((name (or (and key (funcall key entry)) "none"))
             (cell (assoc name groups)))
        (if cell
            (setcdr cell (cons entry (cdr cell)))
          (push (cons name (list entry)) groups))))
    (mapcar (lambda (cell) (cons (car cell) (nreverse (cdr cell))))
            (nreverse groups))))

(defun herdr-status--label-key (entry)
  "Return ENTRY's name, downcased for ordering."
  (downcase (or (herdr--entry-label entry) "")))

(defun herdr-status--harness-key (entry)
  "Return ENTRY's harness."
  (or (alist-get 'agent entry) ""))

(defun herdr-status--terminal-key (entry)
  "Return ENTRY's terminal with every number padded, so t9 comes before t10.
An address such as t1w or machine/t7 sorts by each number it holds."
  (replace-regexp-in-string
   "[0-9]+" (lambda (digits) (format "%08d" (string-to-number digits)))
   (or (alist-get 'terminal_id entry) "") t t))

(defun herdr-status--directory-key (entry)
  "Return the directory ENTRY works in."
  (or (herdr-entry-directory entry) ""))

(defun herdr-status--model-key (entry)
  "Return the model ENTRY sorts under, the ones reporting none last."
  (or (herdr-status--model entry) ""))

(defun herdr-status--context-share (figure)
  "Return the fraction of its window FIGURE says is held, or nil."
  (herdr-usage-share (herdr-usage-parse figure)))

(defun herdr-status--context-key (entry)
  "Return the share of its window ENTRY holds, the ones reporting none last."
  (if-let* ((share (herdr-usage-share (alist-get 'context (herdr-usage entry)))))
      (format "%03d" (round (* 100 share)))
    ""))

(defcustom herdr-status-state-order '("working" "blocked" "idle" "done")
  "The order states sort in, the ones wanting attention first.
A state left out of the list sorts after the ones in it, by name."
  :type '(repeat string)
  :group 'herdr-status)

(defun herdr-status--state-key (entry)
  "Return ENTRY's state behind the rank `herdr-status-state-order' gives it."
  (let* ((state (herdr-status--state entry))
         (rank (or (cl-position state herdr-status-state-order :test #'equal)
                   (length herdr-status-state-order))))
    (format "%02d%s" rank state)))

(defun herdr-status--keys-lessp (keys a b)
  "Return whether A sorts before B by the first of KEYS telling them apart."
  (catch 'order
    (dolist (key keys)
      (let ((x (funcall key a))
            (y (funcall key b)))
        (cond ((string-lessp x y) (throw 'order t))
              ((string-lessp y x) (throw 'order nil)))))
    nil))

(defun herdr-status--sorted (entries)
  "Return ENTRIES in the order `herdr-status--sort' asks for."
  (if-let* ((sort herdr-status--sort)
            (keys (delq nil (mapcar (lambda (column)
                                      (alist-get column herdr-status-sorts
                                                 nil nil #'equal))
                                    (car sort)))))
      (let ((ordered (sort (copy-sequence entries)
                           (lambda (a b) (herdr-status--keys-lessp keys a b)))))
        (if (cdr sort) (nreverse ordered) ordered))
    entries))

(defun herdr-status--section-agents (section)
  "Return the agents the rows drawn under SECTION stand for, in their order.
Every part of the dashboard is a set of its own - one herd's members, a
project's group, the recently used - and this reads that set off what is
on screen, so a section another package inserted answers like the rest."
  (let (entries)
    (cl-labels ((walk (node)
                  (if (eq (eieio-oref node 'type) 'herdr-status-agent)
                      (push (eieio-oref node 'value) entries)
                    (mapc #'walk (eieio-oref node 'children)))))
      (when section (walk section)))
    (nreverse entries)))

(defun herdr-status--entries-in-scope ()
  "Return the agents the part of the dashboard at point lists.
A command reading agents means the section it was invoked over: one
herd, one group, the recently used, or one another package inserted.
Point on a row means the section holding it rather than that row alone.
The agent list and the dashboard at large answer with the agents the
project scope and the active filters leave, read afresh rather than off
the screen, so a filter applies the moment it is added."
  (let ((section (magit-current-section)))
    (while (and section (eq (eieio-oref section 'type) 'herdr-status-agent))
      (setq section (eieio-oref section 'parent)))
    (or (and section
             (not (memq (eieio-oref section 'type)
                        '(herdr-status-root herdr-status-agents)))
             (herdr-status--section-agents section))
        (herdr-status-visible-agents))))

(defun herdr-status-visible-agents ()
  "Return the agents left by the active filters, in the order asked for."
  (herdr-status--sorted
   (cl-remove-if-not
    (lambda (entry)
      (and (cl-every (lambda (filter) (funcall (cdr filter) entry))
                     herdr-status--filters)
           (cl-every (lambda (filter) (herdr-status--field-filter-p filter entry))
                     herdr-status--field-filters)))
    (herdr-status--agents herdr-status--entries))))

;;;; Rendering

(defun herdr-status--state (entry)
  "Return ENTRY's agent state."
  (or (alist-get 'agent_status entry) "unknown"))

(defun herdr-status--state-face (state)
  "Return the face drawing STATE."
  (or (cdr (assoc state herdr-status-state-faces))
      'herdr-status-state-unknown))

(defun herdr-status--pad (value width)
  "Return VALUE, or the empty string, padded on the right to WIDTH."
  (let ((text (or value "")))
    (concat text (make-string (max 0 (- width (string-width text))) ?\s))))

(defun herdr-status--attached-column (entry)
  "Return the marker saying whether Emacs has a buffer for ENTRY.
The marker carries the space separating it from the state glyph, so a nil
`herdr-status-attached-glyph' takes the whole column back."
  (cond
   ((null herdr-status-attached-glyph) "")
   ((herdr--entry-buffer entry)
    (concat (propertize herdr-status-attached-glyph
                        'font-lock-face 'herdr-status-attached)
            " "))
   (t (make-string (1+ (string-width herdr-status-attached-glyph)) ?\s))))

(defun herdr-status--state-glyph (state)
  "Return the glyph candidates standing for STATE."
  (or (cdr (assoc state herdr-status-state-glyphs))
      herdr-status-state-glyph))

(defun herdr-status-state-mark (entry)
  "Return ENTRY's state glyph in its state's face, held to two columns."
  (let ((state (herdr-status--state entry)))
    (herdr-status-mark (herdr-status--state-glyph state)
                       (herdr-status--state-face state))))

(defun herdr-status--state-column (entry)
  "Return the glyph standing for ENTRY's state, in that state's face.
A terminal running no agent has no state to report and is left blank there."
  (let* ((state (herdr-status--state entry))
         (glyph (herdr-status-glyph (herdr-status--state-glyph state))))
    (if (not (alist-get 'agent entry))
        (make-string (string-width glyph) ?\s)
      (propertize glyph
                  'font-lock-face (herdr-status--state-face state)))))

(defun herdr-status--name-width (entries)
  "Return the columns ENTRIES' names take, never past what fits.
The widest name wins where it fits; `herdr-status-name-width' is the
ceiling, and nil makes that a third of the window the dashboard is in."
  (min (herdr-status--width entries #'herdr--entry-label 8)
       (or herdr-status-name-width
           (max 12 (/ (if-let* ((window (get-buffer-window nil t)))
                          (window-body-width window)
                        (frame-width))
                      3)))))

(defvar-local herdr-status--foreground nil
  "Target of the foreground agent the dashboard's names were lit for.")

(defun herdr-status--foreground-target ()
  "Return the target of the foreground agent among those a window shows."
  (when-let* ((shown (delq nil (mapcar (lambda (window)
                                         (herdr-agent-buffer-target
                                          (window-buffer window)))
                                       (window-list-1 nil 'nomini 'visible)))))
    (herdr--entry-target
     (herdr-agent--foreground-entry
      (seq-filter (lambda (entry) (member (herdr--entry-target entry) shown))
                  (herdr-status--agents herdr-status--entries))))))

(defun herdr-status--label-face (entry foreground)
  "Return the face ENTRY's name is drawn in, FOREGROUND the foreground target."
  (cond ((and foreground (equal (herdr--entry-target entry) foreground))
         'herdr-status-label-foreground)
        ((herdr--entry-buffer entry) 'herdr-status-label)
        (t 'herdr-status-label-quiet)))

(defun herdr-status-label (entry &optional entries)
  "Return ENTRY's name in the face the dashboard draws it in.
The foreground agent is picked from ENTRIES, every terminal when nil."
  (let ((herdr-status--entries (or entries (herdr-sessions))))
    (propertize (or (herdr--entry-label entry) "")
                'face (herdr-status--label-face
                       entry (herdr-status--foreground-target)))))

(defun herdr-status--label-column (entry width)
  "Return ENTRY's name in WIDTH columns, lit where Emacs holds its buffer.
A name too long for WIDTH is cut short, since what follows it says which
agent this is as much as the tail of a name does."
  (propertize (herdr-status--pad
               (truncate-string-to-width (or (herdr--entry-label entry) "")
                                         width nil nil t)
               width)
              'herdr-status-label entry
              'font-lock-face (herdr-status--label-face
                               entry herdr-status--foreground)))

(defun herdr-status--recolour-labels (&rest _)
  "Relight every dashboard's names for the agent now in the foreground."
  (herdr-with-terminal-buffer-index
    (dolist (buffer (herdr-status--buffers))
      (with-current-buffer buffer
        (setq herdr-status--foreground (herdr-status--foreground-target))
        (let ((inhibit-read-only t)
              (position (point-min))
              match)
          (with-silent-modifications
            (while (setq match (text-property-not-all
                                position (point-max) 'herdr-status-label nil))
              (setq position (next-single-property-change
                              match 'herdr-status-label nil (point-max)))
              (put-text-property match position 'font-lock-face
                                 (herdr-status--label-face
                                  (get-text-property match 'herdr-status-label)
                                  herdr-status--foreground)))))
        (herdr-status--shade-foreground)))))

(defvar-local herdr-status--foreground-rows nil
  "Overlays shading the foreground agent's rows.")

(defun herdr-status--shade-foreground ()
  "Shade the rows of `herdr-status--foreground' in this dashboard."
  (mapc #'delete-overlay herdr-status--foreground-rows)
  (setq herdr-status--foreground-rows nil)
  (when (and herdr-status-shade-foreground-row herdr-status--foreground)
    (let ((position (point-min))
          match)
      (while (setq match (text-property-not-all
                          position (point-max) 'herdr-status-label nil))
        (setq position (next-single-property-change
                        match 'herdr-status-label nil (point-max)))
        (when (equal (herdr--entry-target (get-text-property match 'herdr-status-label))
                     herdr-status--foreground)
          (let ((overlay (save-excursion
                           (goto-char match)
                           (make-overlay (line-beginning-position)
                                         (min (1+ (line-end-position)) (point-max))))))
            (overlay-put overlay 'face 'herdr-status-foreground-row)
            (overlay-put overlay 'priority -60)
            (push overlay herdr-status--foreground-rows)))))))

(add-hook 'herdr-foreground-functions #'herdr-status--recolour-labels)
(add-hook 'window-buffer-change-functions #'herdr-status--recolour-labels)

(defun herdr-status--nerd-glyph-p (glyph)
  "Return non-nil if GLYPH is drawn from a Private Use Area a Nerd Font patches."
  (seq-some (lambda (char)
              (or (<= #xe000 char #xf8ff) (<= #xf0000 char #xffffd)))
            glyph))

(defun herdr-status--glyph-shown-p (glyph)
  "Return non-nil if this display can draw GLYPH."
  (and (or (not (herdr-status--nerd-glyph-p glyph))
           (if (eq herdr-status-nerd-font 'auto)
               (display-graphic-p)
             herdr-status-nerd-font))
       (seq-every-p #'char-displayable-p glyph)))

(defun herdr-status--glyph-faces (glyph face)
  "Return the faces GLYPH is drawn in, FACE among them.
A glyph out of a Nerd Font is drawn larger than the text beside it, so
it takes `herdr-status-nerd-glyph' over its own colour; a Unicode shape
is already the size of the text and takes FACE alone."
  (if (herdr-status--nerd-glyph-p glyph)
      (cons 'herdr-status-nerd-glyph (ensure-list face))
    face))

(defun herdr-status--glyph-gap (glyph face)
  "Return the space drawn after GLYPH in FACE.
A patched glyph is drawn from a font of its own and scaled down, so it
is not the width of a text column and the fields behind it would sit a
fraction off the rows that have none.  The space takes back whatever the
glyph does not use, which holds the pair at two columns however wide the
glyph is drawn.  A terminal measures in whole columns and needs none of
it."
  (if (not (display-graphic-p))
      " "
    (let* ((shown (propertize glyph 'face (herdr-status--glyph-faces glyph face)))
           (rest (- (* 2 (default-font-width)) (string-pixel-width shown))))
      (if (> rest 0)
          (propertize " " 'display (list 'space :width (list rest)))
        " "))))

(defun herdr-status-glyph (glyph)
  "Return the string GLYPH is drawn as.
GLYPH is one string or a list of candidates, of which the first the
display can show wins.  Where none can, the last is drawn anyway: a
column of tofu still says something was there."
  (let ((candidates (if (listp glyph) glyph (list glyph))))
    (or (seq-find #'herdr-status--glyph-shown-p candidates)
        (car (last candidates))
        "")))

(defun herdr-status-field-glyph (field &optional value)
  "Return the glyph drawn before FIELD holding VALUE, or the empty string.
The context field fills with the share VALUE reports; every other field
takes the same glyph whatever it holds."
  (herdr-status-glyph
   (or (and (eq field 'context) herdr-status-context-glyphs
            (when-let* ((share (herdr-status--context-share value))
                        (last (1- (length herdr-status-context-glyphs))))
              (nth (if (< share 1)
                       (min (1- last) (floor (+ 0.5 (* share last))))
                     last)
                   herdr-status-context-glyphs)))
       (alist-get field herdr-status-field-glyphs))))

(defun herdr-status--cut (value width)
  "Return VALUE cut to WIDTH, carrying the whole of it when it was cut."
  (if (<= (string-width value) width)
      value
    (propertize (truncate-string-to-width value width nil nil t)
                'herdr-status-full value 'help-echo value)))

(defun herdr-status-column-width (field)
  "Return the columns FIELD may take, or nil when it may take what it has."
  (cdr (assq field herdr-status-column-widths)))

(defun herdr-status--field-column (field value width &optional face)
  "Return VALUE behind FIELD's glyph, padded to WIDTH, in FACE.
A nil VALUE keeps the column's width in blanks so the rows stay aligned,
and a zero WIDTH means no row has the field, so nothing is drawn."
  (unless (zerop width)
    (let* ((glyph (herdr-status-field-glyph field value))
           (face (or face 'herdr-status-meta))
           (value (and value (herdr-status--cut value width)))
           (lead (if (string-empty-p glyph)
                     ""
                   (concat (propertize glyph 'font-lock-face
                                       (herdr-status--glyph-faces glyph face))
                           (herdr-status--glyph-gap glyph face)))))
      (if value
          (concat lead (propertize (herdr-status--pad value width)
                                   'font-lock-face face))
        (make-string (+ (string-width lead) width) ?\s)))))

(defun herdr-status--branch (entry)
  "Return the git branch ENTRY's directory is on, or nil outside a repository."
  (herdr-directory-branch (herdr-entry-directory entry)))

(defun herdr-status--model (entry)
  "Return the model ENTRY runs, or nil."
  (alist-get 'model (herdr-usage entry)))

(defun herdr-status--effort (entry)
  "Return the reasoning effort ENTRY answers at, or nil."
  (alist-get 'effort (herdr-usage entry)))

(defun herdr-status--context (entry)
  "Return the context window ENTRY holds, as a figure, or nil."
  (when-let* ((context (alist-get 'context (herdr-usage entry))))
    (herdr-usage-figure context)))

(defvar herdr-status--revisions (make-hash-table :test #'equal)
  "Each agent's last seen revision and when it changed to it.
Keyed by server and terminal.  The time is nil for the revision an
agent was first seen at, as herdr does not say when it began.")

(defun herdr-status--stamp-revisions (entries)
  "Note the time each of ENTRIES is seen moving to a new revision."
  (let ((now (current-time)))
    (dolist (entry entries)
      (when-let* ((revision (alist-get 'revision entry)))
        (let* ((key (cons (herdr--entry-server entry) (alist-get 'terminal_id entry)))
               (seen (gethash key herdr-status--revisions)))
          (unless (equal (car seen) revision)
            (puthash key (cons revision (and seen now)) herdr-status--revisions)))))))

(defvar herdr-status-updated-functions nil
  "Functions answering when an agent last changed, the first non-nil winning.
Each receives the entry and returns a Lisp time or nil.  It runs for
every row on every redraw, so it should answer from what it holds.
When none answers, the time the dashboard saw the agent's herdr
revision change stands in.")

(defun herdr-status--updated-time (entry)
  "Return when ENTRY last changed, or nil when that is not known."
  (or (run-hook-with-args-until-success 'herdr-status-updated-functions entry)
      (herdr-status--revision-time entry)))

(defun herdr-status--revision-time (entry)
  "Return when ENTRY was seen moving to its current revision, or nil."
  (when-let* ((revision (alist-get 'revision entry))
              (seen (gethash (cons (herdr--entry-server entry)
                                   (alist-get 'terminal_id entry))
                             herdr-status--revisions))
              ((equal (car seen) revision)))
    (cdr seen)))

(defcustom herdr-status-updated-formats '("%H:%M" . "%b %e")
  "How the updated field draws a time, a cons of `format-time-string' formats.
The first draws a time from today, the second an earlier one."
  :type '(cons string string)
  :group 'herdr-status)

(defun herdr-status--updated (entry)
  "Return when ENTRY last changed, as far as the dashboard has seen, or nil.
The time comes from `herdr-status-updated-functions', and failing
those from the first redraw that saw the agent's revision change; an
agent that has not changed since the dashboard first saw it has none."
  (when-let* ((time (herdr-status--updated-time entry)))
    (format-time-string
     (if (equal (format-time-string "%F" time) (format-time-string "%F"))
         (car herdr-status-updated-formats)
       (cdr herdr-status-updated-formats))
     time)))

(defun herdr-status--updated-key (entry)
  "Return the time ENTRY last changed, the most recent first, unseen ones last."
  (if-let* ((time (herdr-status--updated-time entry)))
      (format "%020d" (- most-positive-fixnum (floor (float-time time))))
    "~"))

(defcustom herdr-status-columns
  '((terminal :value herdr-status-column-terminal)
    (project :value herdr-status--project-group)
    (branch :value herdr-status--branch)
    (model :value herdr-status--model)
    (effort :value herdr-status--effort)
    (context :value herdr-status--context)
    (updated :value herdr-status--updated)
    (directory :value herdr-status--directory :face herdr-status-path
               :width own))
  "The fields drawn after an agent's name, in the order they are drawn.
Each entry is a symbol naming the field and a plist:

  :value   a function of the entry, or of the entry and the redraw's
           context plist, answering with the field's text or nil.
  :face    the face the text is drawn in, `herdr-status-meta' by default.
  :width   `shared' - the default - measures the field across every row
           and gives them all one width; `own' gives each row the width
           of its own value, for a field whose length says nothing about
           the others.

`herdr-status-field-glyphs' says what leads a field and
`herdr-status-column-widths' what it may take before it is cut short, so
a field added here is drawn whole without touching either."
  :type '(alist :key-type symbol :value-type plist)
  :group 'herdr-status)

(defcustom herdr-status-workspace-columns
  '(terminal branch model effort context updated directory)
  "The fields of `herdr-status-columns' a project or workspace dashboard draws.
The project is left out, as every row would repeat it.
\\[herdr-status-columns-menu] shows or hides each field."
  :type '(repeat symbol)
  :group 'herdr-status)

(defcustom herdr-status-global-columns
  '(terminal project branch model effort context updated directory)
  "The fields of `herdr-status-columns' a global dashboard draws.
\\[herdr-status-columns-menu] shows or hides each field."
  :type '(repeat symbol)
  :group 'herdr-status)

(defun herdr-status--columns-variable ()
  "Return the option naming the fields this dashboard's scope draws."
  (if (or herdr-status--project-root herdr-status--workspace)
      'herdr-status-workspace-columns
    'herdr-status-global-columns))

(defun herdr-status--shown-columns ()
  "Return the entries of `herdr-status-columns' the dashboard draws."
  (let ((fields (symbol-value (herdr-status--columns-variable))))
    (seq-filter (lambda (column) (memq (car column) fields))
                herdr-status-columns)))

(defun herdr-status-pick-columns (fields)
  "Show FIELDS of `herdr-status-columns' in every dashboard of this scope."
  (interactive
   (list (mapcar #'intern
                 (completing-read-multiple
                  "Columns: " (mapcar (lambda (column) (symbol-name (car column)))
                                      herdr-status-columns)
                  nil t
                  (mapconcat (lambda (column) (symbol-name (car column)))
                             (herdr-status--shown-columns) ",")))))
  (herdr-status--show-columns fields))

(defun herdr-status--show-columns (fields)
  "Show FIELDS in this scope's dashboards and redraw every dashboard."
  (customize-set-variable
   (herdr-status--columns-variable)
   (seq-filter (lambda (field) (memq field fields))
               (mapcar #'car herdr-status-columns)))
  (dolist (buffer (herdr-status--buffers))
    (with-current-buffer buffer
      (herdr-status--redraw t))))

;;;###autoload
(defun herdr-status-columns-menu ()
  "Choose the fields of `herdr-status-columns' shown, applying them at once.
The choice holds for every dashboard of this one's scope, project or
global."
  (interactive)
  (herdr-status-choose
   (list (cons "Columns" (mapcar #'car herdr-status-columns)))
   (mapcar (lambda (column) (cons (car column) t))
           (herdr-status--shown-columns))
   (lambda (shown)
     (herdr-status--show-columns (mapcar #'car shown)))))

(defun herdr-status-column-terminal (entry)
  "Return the herdr-core terminal ENTRY runs in."
  (alist-get 'terminal_id entry))

(defun herdr-status-column-workspace (entry)
  "Return the workspace ENTRY's `ws' label names."
  (alist-get 'workspace_id entry))

(defun herdr-status--column-value (field entry context)
  "Return what FIELD says of ENTRY in CONTEXT, or nil."
  (when-let* ((value (plist-get (alist-get field herdr-status-columns) :value)))
    (condition-case nil
        (funcall value entry context)
      (wrong-number-of-arguments (funcall value entry)))))

(defun herdr-status--column-shared-p (field)
  "Return non-nil when FIELD takes one width across every row."
  (not (eq (plist-get (alist-get field herdr-status-columns) :width) 'own)))

(defun herdr-status-field-width (widths field)
  "Return the columns FIELD takes in WIDTHS, or nil for a field of its own."
  (alist-get field (plist-get widths :fields)))

(defun herdr-status--trailing-columns (entry widths context)
  "Return the cells that follow ENTRY's harness column, on WIDTHS.
CONTEXT is the redraw's plist, which `herdr-status-columns' reads what
it needs of from.  A field of its own width comes out as wide as this
row's value; every other field shares one width with the rows around it."
  (mapcar
   (lambda (column)
     (let* ((field (car column))
            (value (herdr-status--column-value field entry context))
            (face (plist-get (cdr column) :face)))
       (if (herdr-status--column-shared-p field)
           (herdr-status--field-column field value
                                       (or (herdr-status-field-width widths field) 0)
                                       face)
         (when value
           (herdr-status--field-column
            field value
            (or (herdr-status-column-width field) (string-width value))
            face)))))
   (herdr-status--shown-columns)))

(defun herdr-status--harness-mark (entry)
  "Return the glyph and face marking ENTRY's harness, or nil."
  (cdr (assoc (alist-get 'agent entry) herdr-status-harness-marks)))

(defun herdr-status--harness-face (entry)
  "Return the face ENTRY's harness is drawn in."
  (or (cdr (herdr-status--harness-mark entry)) 'herdr-status-meta))

(defun herdr-status-mark (glyph face &optional property)
  "Return GLYPH in FACE with the gap holding it to two columns.
GLYPH is what `herdr-status-glyph' takes, one string or a list of
candidates.  The glyph carries its faces under PROPERTY, `face' by
default; a buffer that fontifies its own text passes `font-lock-face'."
  (let ((glyph (herdr-status-glyph glyph)))
    (concat (herdr-status--centred
             glyph (propertize glyph (or property 'face)
                               (herdr-status--glyph-faces glyph face)))
            (herdr-status--glyph-gap glyph face))))

(defun herdr-status--centred (glyph shown)
  "Return SHOWN, the drawing of GLYPH, raised to sit centred on its line.
A Nerd Font glyph is scaled down by `herdr-status-nerd-glyph' and so sits
on the baseline with the height it gave up above it; raising it by half
of that, measured in its own height, centres it."
  (let ((height (face-attribute 'herdr-status-nerd-glyph :height nil t)))
    (if (and (herdr-status--nerd-glyph-p glyph) (floatp height) (< 0 height 1))
        (propertize shown 'display `(raise ,(/ (- 1.0 height) (* 2 height))))
      shown)))

(defun herdr-status-harness-glyph (harness &optional property)
  "Return HARNESS's vendor mark and the gap holding it to two columns, or nil.
The glyph carries its faces under PROPERTY, as `herdr-status-mark' takes it."
  (when-let* ((mark (cdr (assoc harness herdr-status-harness-marks))))
    (herdr-status-mark (car mark) (cdr mark) property)))

(defun herdr-status--harness-column (entry width)
  "Return ENTRY's harness padded to WIDTH, behind its vendor mark."
  (let ((harness (alist-get 'agent entry)))
    (concat (or (herdr-status-harness-glyph harness 'font-lock-face) "  ")
            (propertize (herdr-status--pad harness width)
                        'font-lock-face (herdr-status--harness-face entry)))))

(defun herdr-status--width (entries function minimum &optional field)
  "Return the widest FUNCTION of ENTRIES, never below MINIMUM.
FIELD names the column in `herdr-status-column-widths', which caps it."
  (let ((widest (apply #'max minimum
                       (mapcar (lambda (entry)
                                 (string-width (or (funcall function entry) "")))
                               entries)))
        (cap (and field (herdr-status-column-width field))))
    (if cap (min widest cap) widest)))

(defun herdr-status--directory (entry)
  "Return ENTRY's working directory, shortened for display."
  (when-let* ((cwd (herdr-entry-directory entry)))
    (abbreviate-file-name cwd)))

(defun herdr-status--clickable (line)
  "Return LINE lit under the mouse, so a click on it visits its row."
  (add-text-properties 0 (length line) '(mouse-face highlight) line)
  line)

(defun herdr-status--row (entry widths)
  "Return the single line drawn for ENTRY.
WIDTHS is what `herdr-status--widths' answered."
  (herdr-status--clickable
   (concat
    (herdr-status--attached-column entry)
    (herdr-status--state-column entry) " "
    (string-join
     (delq nil
           (append
            (list (herdr-status--label-column entry (plist-get widths :label))
                  (herdr-status--harness-column entry (plist-get widths :harness)))
            (herdr-status--trailing-columns entry widths nil)))
     "  "))))

(defun herdr-status-agent-row (entry widths)
  "Return the dashboard line for agent ENTRY on WIDTHS.
Sections other packages insert through `herdr-status-sections-functions'
draw an agent on the same columns as the agent list with this."
  (herdr-status--row entry widths))

(defun herdr-status--widths (entries)
  "Return the widths fitting ENTRIES.
The answer carries the label and harness widths, which keep a floor,
and one width per shared field of `herdr-status-columns', which take
exactly the widest value and zero where no entry has one."
  (let ((context nil))
    (list :label (herdr-status--name-width entries)
          :harness (herdr-status--width
                    entries (lambda (entry) (alist-get 'agent entry)) 6 'harness)
          :fields
          (delq nil
                (mapcar
                 (lambda (column)
                   (let ((field (car column)))
                     (when (herdr-status--column-shared-p field)
                       (cons field
                             (herdr-status--width
                              entries
                              (lambda (entry)
                                (herdr-status--column-value field entry context))
                              0 field)))))
                 (herdr-status--shown-columns))))))

(defconst herdr-status--detail-fields
  '(server_key terminal_id workspace_id agent agent_status
               terminal_title_stripped cwd foreground_cwd title terminal_title
               revision tokens interactive_ready)
  "Entry fields shown, in order, when an agent is expanded.")

(defconst herdr-status--detail-width
  (apply #'max (mapcar (lambda (field) (length (symbol-name field)))
                       herdr-status--detail-fields))
  "Width of the key column in an expanded agent, from the longest field.")

(defun herdr-status--insert-field (name value &optional indent)
  "Insert the detail line pairing NAME with VALUE, unless VALUE is empty.
INDENT is how far the line is set in, four columns by default."
  (when (and value (not (equal value "")))
    (insert (make-string (or indent 4) ?\s)
            (propertize (herdr-status--pad name herdr-status--detail-width)
                        'font-lock-face 'herdr-status-detail-key)
            " " value "\n")))

(defun herdr-status--format-value (value)
  "Return VALUE rendered for a detail line."
  (cond
   ((null value) nil)
   ((eq value t) "yes")
   ((eq value :false) "no")
   ((stringp value) value)
   ((numberp value) (number-to-string value))
   ((and (consp value) (consp (car value)))
    (string-join (mapcar (lambda (pair)
                           (format "%s=%s" (car pair)
                                   (herdr-status--format-value (cdr pair))))
                         value)
                 " "))
   (t (format "%s" value))))

(defun herdr-status--insert-alist (alist skip &optional indent)
  "Insert every pair of ALIST whose key is absent from SKIP, set in by INDENT."
  (dolist (pair alist)
    (unless (memq (car pair) skip)
      (herdr-status--insert-field (symbol-name (car pair))
                                  (herdr-status--format-value (cdr pair))
                                  indent))))

(defun herdr-status--insert-details (entry &optional indent)
  "Insert ENTRY's own metadata, set in by INDENT."
  (dolist (field herdr-status--detail-fields)
    (herdr-status--insert-field
     (symbol-name field)
     (herdr-status--format-value (alist-get field entry))
     indent))
  (herdr-status--insert-field
   "buffer" (when-let* ((buffer (herdr--entry-buffer entry)))
              (buffer-name buffer))
   indent))

(defun herdr-status--blank-p (line)
  "Return non-nil when LINE holds nothing but space."
  (string-match-p "\\`[[:space:]]*\\'" line))

(defun herdr-status--squeeze-blanks (lines)
  "Return LINES with runs of blank lines cut to one and none at either end.
The blank between two paragraphs is what tells them apart, so it stays;
the run a dropped tool call leaves behind does not."
  (let ((kept nil))
    (dolist (line lines)
      (unless (and (herdr-status--blank-p line)
                   (or (null kept) (herdr-status--blank-p (car kept))))
        (push line kept)))
    (while (and kept (herdr-status--blank-p (car kept)))
      (pop kept))
    (nreverse kept)))

(defun herdr-status--preview-lines (text)
  "Return the last lines of TEXT worth showing as a preview.
Lines matching `herdr-status-preview-ignore-regexps' are dropped first,
and the blank lines that survive keep the paragraphs apart."
  (let* ((lines (cl-remove-if
                 (lambda (line)
                   (cl-some (lambda (regexp) (string-match-p regexp line))
                            herdr-status-preview-ignore-regexps))
                 (split-string (or text "") "\n")))
         (lines (herdr-status--squeeze-blanks (mapcar #'string-trim lines))))
    (herdr-status--squeeze-blanks
     (last lines herdr-status-preview-lines))))

(defun herdr-status--read-preview (entry)
  "Return ENTRY's recent output as preview lines, asking herdr for it."
  (when-let* ((terminal (alist-get 'terminal_id entry)))
    (condition-case nil
        (herdr-status--preview-lines
         (herdr-terminal-text terminal herdr-status-preview-read-lines))
      (error nil))))

(defun herdr-status--preview (entry)
  "Return ENTRY's preview lines, read again once they are stale.
A redraw an event asks for comes in bursts, and reading every visible
terminal again in each of them is what makes the dashboard crawl, so what
was read stays good for `herdr-status-preview-ttl' seconds."
  (when (> herdr-status-preview-lines 0)
    (when-let* ((key (alist-get 'terminal_id entry)))
      (let ((cached (assoc key herdr-status--previews)))
        (if (and cached
                 (< (float-time (time-since (cadr cached)))
                    herdr-status-preview-ttl))
            (cddr cached)
          (let* ((herdr--request-missed nil)
                 (lines (herdr-status--read-preview entry)))
            (if herdr--request-missed
                (or lines (cddr cached))
              (setq herdr-status--previews
                    (cons (cons key (cons (current-time) lines))
                          (assoc-delete-all key herdr-status--previews)))
              lines)))))))

(declare-function memex-markdown-render "ext:memex-markdown" (markdown &optional code))

(defun herdr-status--markdown-renderer ()
  "Return the markdown renderer to draw previews with, or nil for none.
memex carries one and herdr does not require it, so it is looked for at
draw time and loaded where it is installed."
  (and herdr-status-preview-markdown
       (or (and (fboundp 'memex-markdown-render) #'memex-markdown-render)
           (and (locate-library "memex-markdown")
                (require 'memex-markdown nil t)
                #'memex-markdown-render))))

(defun herdr-status--render-preview (lines)
  "Return LINES as a renderer draws them, or unchanged without one."
  (if-let* ((render (herdr-status--markdown-renderer))
            (text (condition-case nil
                      (funcall render (string-join lines "\n"))
                    (error nil))))
      (herdr-status--squeeze-blanks
       (split-string (string-trim-right text) "\n"))
    lines))

(defun herdr-status--insert-preview (entry &optional rule)
  "Insert the last thing ENTRY showed, each line behind RULE.
A RULE marks the lines as an agent's own words, drawn in that harness's
colour; without one the lines are set in by its width instead, which is
what a plain terminal's scrollback gets.  A line the harness prints about
itself is drawn apart from the words around it."
  (when-let* ((lines (herdr-status--preview entry)))
    (let ((first (point))
          (prefix (if rule
                      (concat " "
                              (propertize rule 'font-lock-face
                                          (herdr-status--harness-face entry))
                              " ")
                    (make-string (+ 2 (string-width
                                       herdr-status-preview-rule))
                                 ?\s))))
      (dolist (line (herdr-status--render-preview lines))
        (insert prefix
                (if (string-match-p herdr-status-preview-status-regexp line)
                    (propertize line 'font-lock-face
                                'herdr-status-preview-status)
                  line)
                "\n"))
      (herdr-status--air-above first))))

(defun herdr-status--air-above (start)
  "Lift the line beginning at START off the one above it."
  (when (> herdr-status-preview-spacing 0)
    (when-let* ((end (save-excursion
                       (goto-char start)
                       (and (search-forward "\n" nil t) (point)))))
      (put-text-property (1- end) end 'line-height
                         (list (+ (default-line-height)
                                  herdr-status-preview-spacing)
                               0)))))

(defun herdr-status--insert-body (entry rule details)
  "Insert ENTRY's preview behind RULE, then its DETAILS when asked for.
DETAILS is called with the indent its lines take, and only where
`herdr-status-show-details' is on, so every row opens on what its
terminal last showed and nothing else.  Only an agent writes markdown,
so a plain terminal's scrollback is drawn as the lines it came in."
  (let ((herdr-status-preview-markdown
         (and herdr-status-preview-markdown (alist-get 'agent entry) t)))
    (herdr-status--insert-preview entry rule))
  (when herdr-status-show-details
    (funcall details 2)))

(defun herdr-status--adapter-status (entry)
  "Return the adapter fields for ENTRY, fetching them at most once."
  (let ((target (herdr--entry-target entry)))
    (when target
      (if-let* ((cached (assoc target herdr-status--details)))
          (cdr cached)
        (let* ((herdr--request-missed nil)
               (status (condition-case nil
                           (herdr-agent-status target)
                         (error nil))))
          (unless herdr--request-missed
            (push (cons target status) herdr-status--details))
          status)))))

(defun herdr-status--insert-adapter (entry &optional indent)
  "Insert the fields ENTRY's adapter reports beyond the entry itself.
INDENT is how far the lines are set in."
  (when-let* ((status (herdr-status--adapter-status entry)))
    (herdr-status--insert-alist status (mapcar #'car entry) indent)))

(defcustom herdr-status-expanded-states '("working")
  "Agent states whose rows start expanded, showing the agent's preview.
Rows in any other state start collapsed and open with `TAB'.  Nil starts
every row collapsed.  A row the dashboard has drawn before keeps the
state it was last in, so this speaks only for a row drawn the first time."
  :type '(repeat string)
  :group 'herdr-status)

(defun herdr-status--insert-agent (entry widths)
  "Insert ENTRY as one collapsible row, its columns aligned on WIDTHS."
  (magit-insert-section (herdr-status-agent
                         entry (not (member (herdr-status--state entry)
                                            herdr-status-expanded-states)))
    (magit-insert-heading (herdr-status--row entry widths))
    (magit-insert-section-body
      (herdr-status--insert-body
       entry herdr-status-preview-rule
       (lambda (indent)
         (herdr-status--insert-details entry indent)
         (herdr-status--insert-adapter entry indent))))))

(defcustom herdr-status-counted-states '("working" "blocked")
  "The states the agents heading counts, in the order it says them.
An agent in one of these is waiting on someone: the rest are counted
only by the heading's own total."
  :type '(repeat string)
  :group 'herdr-status)

(defun herdr-status--state-summary (entries)
  "Return how many of ENTRIES are in each state worth counting."
  (when-let* ((counts (delq nil
                            (mapcar
                             (lambda (state)
                               (let ((count (cl-count state entries
                                                      :key #'herdr-status--state
                                                      :test #'equal)))
                                 (when (> count 0)
                                   (format "%d %s" count state))))
                             herdr-status-counted-states))))
    (propertize (concat "  · " (string-join counts " · "))
                'font-lock-face 'herdr-status-meta)))

(defun herdr-status--sort-summary ()
  "Return the order the agents are in, rendered for their heading."
  (when herdr-status--sort
    (propertize (format "  · by %s%s" (string-join (car herdr-status--sort) ", ")
                        (if (cdr herdr-status--sort) " ↑" " ↓"))
                'font-lock-face 'herdr-status-meta)))

(defun herdr-status--group-summary ()
  "Return the unit the agents are grouped by, rendered for their heading."
  (when herdr-status--grouping
    (propertize (format "  · in %s" (herdr-status-group-unit))
                'font-lock-face 'herdr-status-meta)))

(defun herdr-status--filter-summary ()
  "Return the active filters rendered for the agents heading."
  (when (or herdr-status--filters herdr-status--field-filters)
    (concat "  "
            (propertize (string-join
                         (append
                          (mapcar (lambda (filter)
                                    (format "%s=%s" (car filter)
                                            (string-join (cdr filter) ",")))
                                  herdr-status--field-filters)
                          (mapcar (lambda (filter) (symbol-name (car filter)))
                                  (reverse herdr-status--filters)))
                         " ")
                        'font-lock-face 'herdr-status-active-filter))))

(defun herdr-status--unreachable-summary ()
  "Return a note that the core answered nothing, or nil where it did."
  (when herdr-status--unreachable
    (propertize "  · core unreachable" 'font-lock-face 'herdr-status-state-blocked)))

(defun herdr-status-recent-agents ()
  "Return the dashboard's agents in most-recently-used order."
  (delq nil
        (mapcar (lambda (target)
                  (cl-find target
                           (herdr-status--agents herdr-status--entries)
                           :key #'herdr--entry-target :test #'equal))
                herdr--recent-session-targets)))

(defun herdr-status--insert-recent (widths)
  "Insert the recently used agents, most recent first, on WIDTHS."
  (let ((entries (herdr-status-recent-agents)))
    (when entries
      (magit-insert-section (herdr-status-recent)
        (magit-insert-heading (format "Recent %d" (length entries)))
        (dolist (entry entries)
          (herdr-status--insert-agent entry widths))))))

(defun herdr-status--members-heading (label members)
  "Return the heading of a section holding MEMBERS under LABEL."
  (concat (propertize label 'font-lock-face 'herdr-status-label)
          (propertize (format "  · %d member%s" (length members)
                              (if (= 1 (length members)) "" "s"))
                      'font-lock-face 'herdr-status-meta)))

(defun herdr-status--insert-herds (widths)
  "Insert one collapsible section per herd the listed terminals form.
WIDTHS draws a member on the same columns as the agent list, an agent
as an agent row and a plain terminal as a terminal row.  Nothing is
drawn where no terminal names a herd."
  (when-let* ((members (append (herdr-status--agents herdr-status--entries)
                               herdr-status--terminals))
              (herds (herdr-herds members)))
    (magit-insert-section (herdr-status-herds nil t)
      (magit-insert-heading
        (propertize (format "Herds %d" (length herds))
                    'font-lock-face 'magit-section-heading))
      (pcase-dolist (`(,herd . ,members) herds)
        (magit-insert-section (herdr-status-herd herd)
          (magit-insert-heading
            (herdr-status--members-heading (herdr-herd-label herd) members))
          (magit-insert-section-body
            (dolist (entry members)
              (if (alist-get 'agent entry)
                  (herdr-status--insert-agent entry widths)
                (herdr-status--insert-terminal entry widths)))))))))

(defun herdr-status--insert-agents (widths)
  "Insert the filtered agent list on WIDTHS."
  (let ((visible (herdr-status-visible-agents))
        (total (length (herdr-status--agents herdr-status--entries))))
    (magit-insert-section (herdr-status-agents)
      (magit-insert-heading
        (concat (propertize (if (= (length visible) total)
                                (format "Agents %d" total)
                              (format "Agents %d/%d" (length visible) total))
                            'font-lock-face 'magit-section-heading)
                (herdr-status--state-summary visible)
                (herdr-status--group-summary)
                (herdr-status--sort-summary)
                (herdr-status--filter-summary)
                (herdr-status--unreachable-summary)))
      (cond
       ((null visible) (insert "  No agent matches.\n"))
       (herdr-status--grouping
        (pcase-dolist (`(,name . ,members) (herdr-status--grouped visible))
          (magit-insert-section (herdr-status-group name)
            (magit-insert-heading (herdr-status--members-heading name members))
            (magit-insert-section-body
              (dolist (entry members)
                (herdr-status--insert-agent entry widths))))))
       (t
        (dolist (entry visible)
          (herdr-status--insert-agent entry widths)))))))

(defun herdr-status--insert-terminals (widths)
  "Insert the terminals running no agent.
WIDTHS holds the same column widths the agents are drawn on, so a
terminal lines up with them."
  (let ((terminals herdr-status--terminals))
    (when terminals
      (magit-insert-section (herdr-status-terminals nil t)
        (magit-insert-heading (format "Terminals %d" (length terminals)))
        (dolist (terminal terminals)
          (herdr-status--insert-terminal terminal widths))))))

(defun herdr-status--insert-terminal (terminal widths)
  "Insert TERMINAL, running no agent, as one collapsed row on WIDTHS."
  (magit-insert-section (herdr-status-terminal terminal t)
    (magit-insert-heading (herdr-status--row terminal widths))
    (magit-insert-section-body
      (herdr-status--insert-body
       terminal nil
       (lambda (indent)
         (herdr-status--insert-alist terminal '(server_key) indent))))))

;;;; Mode

(defvar-keymap herdr-status-mode-map
  :doc "Keymap for `herdr-status-mode'.
The keys a package outside herdr takes up - `s', `m' and `t' are memex's -
are bound by that package and unbound where it is not installed."
  :parent magit-section-mode-map
  "?" #'herdr-status-dispatch
  "RET" #'herdr-status-visit
  "<follow-link>" 'mouse-face
  "<mouse-2>" #'herdr-status-mouse-visit
  "<double-mouse-1>" #'herdr-status-mouse-toggle-section
  "o" #'herdr-status-visit-other-window
  "R" #'herdr-status-rename
  "M-R" #'herdr-status-rename-afresh
  "d" #'herdr-status-detach
  "x" #'herdr-status-stop
  "X" #'herdr-status-restart
  "B" #'herdr-status-branch
  "r" #'herdr-status-resume
  "f" #'herdr-status-filter
  "O" #'herdr-status-sort
  "h" #'herdr-herd-dispatch
  "n" #'herdr-status-new
  "N" #'herdr-status-new-choosing
  "e" #'herdr-status-toggle-expanded
  "u" #'herdr-status-toggle-grouping
  "U" #'herdr-status-group-by
  "c" #'herdr-status-columns-menu
  "i" #'herdr-status-toggle-details
  "g" #'herdr-status-refresh
  "p" #'herdr-status-toggle-project
  "Z" #'herdr-restart-server
  "M-Z" #'herdr-update
  "q" #'herdr-status-quit)

(defun herdr-status-quit ()
  "Quit the dashboard's window the way `quit-window' does, past other dashboards.
The window goes back to the buffer it showed before any dashboard, and
is deleted when it was made to show one, as `magit-status' does."
  (interactive)
  (let ((window (selected-window))
        seen)
    (while (and (window-live-p window)
                (not (memq (window-buffer window) seen))
                (with-current-buffer (window-buffer window)
                  (derived-mode-p 'herdr-status-mode)))
      (push (window-buffer window) seen)
      (with-selected-window window
        (quit-window)))))

(defun herdr-status--widen-fringe ()
  "Give every window showing the dashboard its own left fringe and margin."
  (dolist (window (get-buffer-window-list nil nil t))
    (when (and herdr-status-left-fringe-width (display-graphic-p))
      (let ((fringes (window-fringes window)))
        (unless (eq (car fringes) herdr-status-left-fringe-width)
          (set-window-fringes window herdr-status-left-fringe-width
                              (nth 1 fringes)))))
    (when (and (> left-margin-width 0)
               (not (eq (or (car (window-margins window)) 0)
                        left-margin-width)))
      (set-window-margins window left-margin-width
                          (cdr (window-margins window))))))

(defcustom herdr-status-echo-cut-fields t
  "Whether a field cut to its column is echoed whole as point crosses it.
The echo area is the room a column has not got.  Nil leaves the cut
value to the mouse, which reads it from `help-echo' either way."
  :type 'boolean
  :group 'herdr-status)

(defun herdr-status-field-at (position)
  "Return the whole value of the field cut short at POSITION, or nil."
  (or (get-text-property position 'herdr-status-full)
      (and (> position (point-min))
           (get-text-property (1- position) 'herdr-status-full))))

(defun herdr-status--echo-cut-field ()
  "Echo the whole value of the field point stands in, when it was cut."
  (when (and herdr-status-echo-cut-fields
             (not (or executing-kbd-macro
                      (minibufferp)
                      (current-message))))
    (when-let* ((value (herdr-status-field-at (point))))
      (let ((message-log-max nil))
        (message "%s" value)))))

(defvar herdr-status--evil-set-up nil
  "Non-nil once `herdr-status-evil-setup' has run.")

(define-derived-mode herdr-status-mode magit-section-mode "Herdr"
  "Major mode for the herdr status dashboard."
  :group 'herdr-status
  (setq-local revert-buffer-function
              (lambda (&rest _) (herdr-status-refresh))
              herdr-entries-in-scope-function #'herdr-status--entries-in-scope)
  (when herdr-status-visibility-indicators
    (setq-local magit-section-visibility-indicators
                herdr-status-visibility-indicators))
  (when (characterp (car (magit-section-visibility-indicator)))
    (setq-local left-margin-width 2))
  (add-hook 'magit-section-set-visibility-hook
            #'herdr-status--kept-visibility nil t)
  (add-hook 'window-configuration-change-hook
            #'herdr-status--widen-fringe nil t)
  (add-hook 'post-command-hook #'herdr-status--echo-cut-field nil t)
  (add-hook 'window-buffer-change-functions #'herdr-status--shown nil t)
  (when (and (featurep 'evil) (not herdr-status--evil-set-up))
    (herdr-status-evil-setup)
    (setq herdr-status--evil-set-up t)))

(defvar herdr-status--refreshing nil
  "Non-nil while a redraw is running anywhere.
Every request waits in `accept-process-output', which runs the timers
that fall due meanwhile, and the redraw timer is one of them.  Without
this a redraw calls itself from inside its own requests until Emacs
runs out of stack.")

(defun herdr-status-refresh ()
  "Re-fetch the herdr-core terminals and redraw the dashboard.
The dashboard redraws as herdr answers, without waiting for it."
  (interactive)
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (unless herdr-status--refreshing
    (herdr-status--refresh-rounds)))

(defun herdr-status--sections (section)
  "Return SECTION and every section under it."
  (cons section (mapcan #'herdr-status--sections
                        (copy-sequence (oref section children)))))

(defun herdr-status--visibility-key (section)
  "Return the key SECTION's visibility is kept under across redraws.
An agent or terminal row goes by its terminal, since herdr reports the rest
of its record anew on every fetch; any other section by its value.  Each
is keyed along its parents, so one agent keeps a state per list it is in."
  (let (key)
    (while section
      (let ((type (oref section type))
            (value (oref section value)))
        (push (cons type (if (memq type '(herdr-status-agent herdr-status-terminal))
                             (or (herdr--entry-target value)
                                 (alist-get 'terminal_id value))
                           value))
              key))
      (setq section (oref section parent)))
    key))

(defun herdr-status--recorded-visibility ()
  "Return whether each section of this dashboard is hidden, by its key."
  (let ((visibility (make-hash-table :test #'equal)))
    (when magit-root-section
      (dolist (section (herdr-status--sections magit-root-section))
        (puthash (herdr-status--visibility-key section) (oref section hidden)
                 visibility)))
    visibility))

(defun herdr-status--kept-visibility (section)
  "Return `hide' or `show' for SECTION as it was before the redraw, or nil.
Nil leaves a section the dashboard has not drawn before to its default."
  (when herdr-status--visibility
    (pcase (gethash (herdr-status--visibility-key section)
                    herdr-status--visibility 'unseen)
      ('unseen nil)
      ('nil 'show)
      (_ 'hide))))

(defvar herdr-status-refresh-hook nil
  "Functions run in a dashboard buffer once it has been drawn.
An automatic refresh runs them once, after its last round.
`herdr-status-cached-agents' answers with the entries it was drawn from,
so what a hook wants of them costs no further request.  After an
automatic refresh they run under its `herdr-prefetch-rounds' answers,
where a read herdr has not answered reads as unreachable; beyond herdr
requests they must not wait on another process.")

(defvar herdr-status-sections-functions nil
  "Functions inserting sections at the top of the dashboard.
Each is called inside the root section, before the recent agents, with
the agent entries and the column widths the redraw computed, and
inserts nothing when it has nothing to show.")

(define-widget 'herdr-status-sections 'lazy
  "The sections a dashboard draws, in order."
  :type '(repeat (choice (const :tag "Recently used agents" recent)
                         (const :tag "Herds" herds)
                         (const :tag "Agents" agents)
                         (const :tag "Terminals without an agent" terminals))))

(defcustom herdr-status-sections '(recent herds agents terminals)
  "The sections the global dashboard draws, in the order it draws them.
A section left out is not drawn; `herdr-status-sections-functions' still
inserts above all of them."
  :type 'herdr-status-sections
  :group 'herdr-status)

(defcustom herdr-status-workspace-sections '(recent herds agents terminals)
  "The sections a project or workspace dashboard draws, in order.
As `herdr-status-sections' is for the global dashboard."
  :type 'herdr-status-sections
  :group 'herdr-status)

(defun herdr-status--scope-sections ()
  "Return the sections this dashboard's scope draws."
  (if (or herdr-status--project-root herdr-status--workspace)
      herdr-status-workspace-sections
    herdr-status-sections))

(defun herdr-status-redraw-inhibited-p ()
  "Return non-nil while something laid over this dashboard holds its rows."
  (run-hook-with-args-until-success 'herdr-status-redraw-inhibit-functions))

(defun herdr-status--defer-redraw (cached)
  "Put this buffer's redraw off, CACHED or not, until its inhibitors let go."
  (unless (and cached (eq herdr-status--deferred 'fetch))
    (setq herdr-status--deferred (if cached 'cached 'fetch)))
  (unless herdr-status--deferred-timer
    (setq herdr-status--deferred-timer
          (run-with-timer herdr-status-refresh-delay herdr-status-refresh-delay
                          #'herdr-status--redraw-deferred))))

(defun herdr-status--redraw-deferred ()
  "Run the redraws that waited, in every dashboard whose inhibitors let go."
  (let (waiting)
    (dolist (buffer (herdr-status--buffers))
      (with-current-buffer buffer
        (when herdr-status--deferred
          (if (or herdr-status--refreshing
                  (herdr-status-redraw-inhibited-p)
                  (and (not (eq herdr-status--deferred 'cached))
                       (herdr-status--input-busy-p)))
              (setq waiting t)
            (let ((cached (eq herdr-status--deferred 'cached)))
              (setq herdr-status--deferred nil)
              (herdr-status--refresh-rounds cached))))))
    (unless waiting
      (cancel-timer herdr-status--deferred-timer)
      (setq herdr-status--deferred-timer nil))))

(defun herdr-status--redraw (&optional cached)
  "Re-fetch and redraw the dashboard in the current buffer.
With CACHED, redraw from the records the last fetch left instead.
A dashboard whose rows something else is holding waits instead: the
redraw is put off and run once every inhibitor has let go."
  (if (herdr-status-redraw-inhibited-p)
      (herdr-status--defer-redraw cached)
    (herdr-status--draw cached)))

(defun herdr-status--separated (insert)
  "Call INSERT, and follow what it inserts with a blank line, as Magit does.
The blank line belongs to the last section INSERT drew, so collapsing
that section folds it away too."
  (let ((start (point)))
    (funcall insert)
    (unless (= start (point))
      (let ((section (car (last (oref magit-insert-section--current children)))))
        (insert ?\n)
        (when (and section (= (oref section end) (1- (point))))
          (oset section end (if (markerp (oref section end)) (point-marker) (point)))
          (magit-section--set-section-properties section))))))

(defun herdr-status--draw (cached)
  "Redraw the dashboard in the current buffer, asking herdr unless CACHED."
  (unwind-protect
      (herdr-with-directory-cache
        (herdr-status--draw-1 cached))
    (herdr-status--keep-root)))

(defun herdr-status--draw-recording ()
  "Read this dashboard's records from herdr for a draw that is not cached.
Inside a `herdr-prefetch-rounds' run the reads are answered from the
round's answers, and a read the round lacks reads as unreachable."
  (herdr-with-request-cache
    (setq herdr-status--entries (herdr-status--collect-entries)
          herdr-status--terminals (herdr-status--collect-terminals)
          herdr-status--details nil))
  (herdr-follow-labels herdr-status--entries)
  (herdr-status--stamp-revisions herdr-status--entries))

(defun herdr-status--keep-root ()
  "Leave an empty root section unless a draw finished one.
`magit-section-mode' reads the root after every command, so a draw that
fails before inserting it, or partway through, would raise on each one."
  (unless (and magit-root-section (oref magit-root-section end))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (setq magit-root-section nil)
      (magit-insert-section (herdr-status-root)))))

(defun herdr-status--draw-1 (cached)
  "Redraw the dashboard in the current buffer, asking herdr unless CACHED."
  (let ((herdr-status--refreshing t)
        (inhibit-read-only t)
        (line (line-number-at-pos))
        (starts (mapcar (lambda (window) (cons window (window-start window)))
                        (get-buffer-window-list nil nil t))))
    (setq herdr-status--visibility (herdr-status--recorded-visibility))
    (let ((herdr--request-missed nil))
      (unless cached
        (herdr-status--draw-recording))
      (unless (or cached herdr--request-missed)
        (herdr--prune-session-targets herdr-status--entries)))
    (let ((scope (herdr-status--scope-predicate)))
      (when scope
        (setq herdr-status--entries (seq-filter scope herdr-status--entries)
              herdr-status--terminals (seq-filter scope herdr-status--terminals))))
    (setq-local header-line-format
                (concat " Herdr · "
                        (cond (herdr-status--workspace
                               (format "Workspace %s" herdr-status--workspace))
                              (herdr-status--project-root
                               (abbreviate-file-name herdr-status--project-root))
                              (t "Global"))))
    (let ((widths (herdr-status--widths
                   (append (herdr-status--agents herdr-status--entries)
                           herdr-status--terminals))))
      (setq herdr-status--foreground (herdr-status--foreground-target))
      (erase-buffer)
      (magit-insert-section (herdr-status-root)
        (insert ?\n)
        (herdr-status--separated
         (lambda ()
           (run-hook-with-args 'herdr-status-sections-functions
                               (herdr-status--agents herdr-status--entries)
                               widths)))
        (dolist (section (herdr-status--scope-sections))
          (herdr-status--separated
           (lambda ()
             (pcase section
               ('recent (herdr-status--insert-recent widths))
               ('herds (herdr-status--insert-herds widths))
               ('agents (herdr-status--insert-agents widths))
               ('terminals (herdr-status--insert-terminals widths)))))))
      ;; Magit leaves the root's own text unowned, and a region starting
      ;; there would hand `magit-region-sections' no section.
      (magit-section--set-section-properties magit-root-section)
      (let ((magit-section-cache-visibility nil))
        (magit-section-show magit-root-section)))
    (goto-char (point-min))
    (forward-line (1- line))
    (pcase-dolist (`(,window . ,start) starts)
      (when (window-live-p window)
        (set-window-start window (min start (point-max)) t)))
    (herdr-status--shade-foreground)
    (unless herdr--request-recording
      (run-hooks 'herdr-status-refresh-hook))))

(defun herdr-status--expanded-sections ()
  "Return the agent rows `herdr-status-expanded-states' speaks for.
An empty list speaks for every agent row, so the toggle still has
something to open once the states have been cleared."
  (seq-filter
   (lambda (section)
     (and (eq (oref section type) 'herdr-status-agent)
          (or (null herdr-status-expanded-states)
              (member (herdr-status--state (oref section value))
                      herdr-status-expanded-states))))
   (herdr-status--sections magit-root-section)))

(defun herdr-status-toggle-expanded ()
  "Open every row `herdr-status-expanded-states' names, or close them all.
Closes them when none of them is closed already."
  (interactive)
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (let* ((sections (herdr-status--expanded-sections))
         (closed (seq-some (lambda (section) (oref section hidden)) sections)))
    (unless sections
      (user-error "No agent row to open"))
    (dolist (section sections)
      (if closed (magit-section-show section) (magit-section-hide section)))))

(defun herdr-status-toggle-details ()
  "Show or hide the metadata under the expanded agents of this dashboard."
  (interactive)
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (setq-local herdr-status-show-details (not herdr-status-show-details))
  (herdr-status-refresh))

(defun herdr-status--show (&optional project-root workspace)
  "Show the dashboard scoped to PROJECT-ROOT or WORKSPACE, globally when nil.
WORKSPACE is a workspace label."
  (let ((directory (or project-root default-directory))
        (buffer (get-buffer-create
                 (funcall herdr-status-buffer-name-function))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'herdr-status-mode)
        (herdr-status-mode))
      (setq default-directory (file-name-as-directory (expand-file-name directory))
            herdr-status--project-root project-root
            herdr-status--workspace workspace)
      (herdr-status-refresh))
    (let ((display-buffer-overriding-action herdr-status-display-action))
      (pop-to-buffer buffer))))

;;;###autoload
(defun herdr-status ()
  "Show the global herdr dashboard across every project.
Use `herdr-project-status' to show only the current project's entries."
  (interactive)
  (herdr-status--show))

;;;###autoload
(defun herdr-project-status ()
  "Show the herdr dashboard for the current project.
Scope agents, recent agents, herds, and terminals to the project returned by
`herdr-project-root-function'.  Signal a user error outside a project."
  (interactive)
  (let ((root (herdr-status--project-root default-directory)))
    (unless root
      (user-error "No project for %s" (abbreviate-file-name default-directory)))
    (herdr-status--show (file-name-as-directory (expand-file-name root)))))

;;;###autoload
(defun herdr-workspace-status (&optional label)
  "Show the herdr dashboard for the workspace labelled LABEL.
LABEL defaults to the current editor workspace's.  The dashboard holds
the terminals whose `ws' label names that workspace."
  (interactive)
  (let ((label (or label (herdr-current-workspace-label)
                   (user-error "No current editor workspace"))))
    (herdr-status--show nil label)))

;;;###autoload
(defun herdr-status-toggle-project ()
  "Switch between the global and project dashboards.
Outside a dashboard, open the current project's dashboard."
  (interactive)
  (if (and (derived-mode-p 'herdr-status-mode)
           (or herdr-status--project-root herdr-status--workspace))
      (herdr-status)
    (herdr-project-status)))

;;;; Refreshing on herdr events

(defun herdr-status--buffers ()
  "Return every live dashboard buffer."
  (cl-remove-if-not
   (lambda (buffer)
     (with-current-buffer buffer (derived-mode-p 'herdr-status-mode)))
   (buffer-list)))

(defvar-local herdr-status--stale nil
  "Non-nil when a refresh passed this dashboard by because no window showed it.")

(defun herdr-status--input-busy-p ()
  "Return non-nil while the user is typing or a minibuffer is open.
The user counts as typing until `herdr-status-input-settle' seconds
have passed since their last input, and whenever Emacs is not idle."
  (or (input-pending-p)
      (active-minibuffer-window)
      (let ((idle (current-idle-time)))
        (or (null idle)
            (< (float-time idle) herdr-status-input-settle)))))

(defun herdr-status--refresh-buffers ()
  "Redraw every dashboard a window shows, and mark the others stale.
While the user is typing or a minibuffer is open the redraw waits for
the next idle spell instead, unless a lifecycle event asked for it."
  (let ((urgent herdr-status--urgent))
    (setq herdr-status--timer nil
          herdr-status--urgent nil)
    (if (and (not urgent) (herdr-status--input-busy-p))
        (herdr-status-request-refresh)
      (herdr-status--refresh-shown-buffers))))

(defun herdr-status--refresh-rounds (&optional cached)
  "Refresh this dashboard through one `herdr-prefetch-rounds' call.
Each round redraws it with `herdr-status--redraw-round', from the records
the last fetch left when CACHED, and `herdr-status-refresh-hook' runs once
every server has settled, unless the last draw was put off: the hook then
runs after the put-off draw instead.  A refresh that is not CACHED takes
over from the one before it, whose answers stand in for reads still out,
and from the CACHED refreshes started before it, which stop drawing."
  (let ((buffer (current-buffer))
        (lead (and cached herdr-status--rounds))
        (rounds nil))
    (herdr-prefetch-rounds
     (lambda ()
       (unless rounds
         (setq rounds herdr--request-recording)
         (unless cached
           (setq lead rounds)
           (with-current-buffer buffer (setq herdr-status--rounds rounds))))
       (when (herdr-status--current-rounds-p buffer lead)
         (herdr-status--redraw-round buffer cached)))
     (lambda (_)
       (when (herdr-status--current-rounds-p buffer lead)
         (with-current-buffer buffer
           (unless herdr-status--deferred
             (let ((herdr--request-recording rounds))
               (run-hooks 'herdr-status-refresh-hook))))))
     (lambda (error)
       (unless (memq 'herdr-error (get (car error) 'error-conditions))
         (signal (car error) (cdr error))))
     herdr-status--rounds)))

(defun herdr-status--current-rounds-p (buffer lead)
  "Return non-nil when a refresh led by LEAD may still draw dashboard BUFFER.
LEAD is the refresh that is not cached it started under, which gives way
to the next such refresh."
  (and (buffer-live-p buffer)
       (eq lead (buffer-local-value 'herdr-status--rounds buffer))))

(defun herdr-status--redraw-round (buffer &optional cached)
  "Redraw dashboard BUFFER for a round, from its last records when CACHED."
  (with-current-buffer buffer
    (herdr-status--redraw cached)))

(defun herdr-status--refresh-shown-buffers ()
  "Redraw every dashboard a window shows, and mark the others stale."
  (dolist (buffer (herdr-status--buffers))
    (with-current-buffer buffer
      (if (not (get-buffer-window buffer t))
          (setq herdr-status--stale t)
        (setq herdr-status--stale nil)
        (herdr-status--refresh-rounds)))))

(defun herdr-status--shown (_window)
  "Refresh this dashboard once a window shows it again, when it is stale."
  (when herdr-status--stale
    (herdr-status-request-refresh)))

(defun herdr-status-cached-agents ()
  "Return the agent entries this dashboard drew from its last fetch."
  (herdr-status--agents herdr-status--entries))

(defun herdr-status-redraw-cached (&optional ready-p)
  "Redraw every live dashboard from its last fetched records, now.
A change that lives only in Emacs needs no round trip to herdr, so this
costs a few milliseconds where a fetched refresh costs hundreds and waits
for idle time first.  With READY-P, a dashboard where it returns nil is
scheduled for a fetched refresh instead.  Return non-nil when every
dashboard redrew.  Honours `herdr-status-auto-refresh'."
  (let ((complete t))
    (when herdr-status-auto-refresh
      (dolist (buffer (herdr-status--buffers))
        (with-current-buffer buffer
          (cond
           (herdr-status--refreshing nil)
           ((or (null ready-p) (funcall ready-p))
            (herdr-status--refresh-rounds t))
           (t
            (setq complete nil)
            (herdr-status-request-refresh))))))
    complete))

(defun herdr-status-request-refresh (&optional urgent)
  "Schedule a redraw of every live dashboard buffer.
Redraws coalesce on one timer, so calling this often is cheap.  A
request made while Emacs is idle, as an event from herdr is, runs on a
plain timer: an idle timer waits for the next idle spell, which needs a
keypress to begin.  With URGENT the redraw runs after
`herdr-status-refresh-delay' even while the user types."
  (when (and herdr-status-auto-refresh
             (or (null herdr-status--timer)
                 (and urgent (not herdr-status--urgent)))
             (herdr-status--buffers))
    (when herdr-status--timer
      (cancel-timer herdr-status--timer))
    (setq herdr-status--urgent (and urgent t))
    (let ((delay (if urgent
                     herdr-status-refresh-delay
                   (max herdr-status-refresh-delay herdr-status-input-settle))))
      (setq herdr-status--timer
            (if (or urgent (current-idle-time))
                (run-with-timer delay nil #'herdr-status--refresh-buffers)
              (run-with-idle-timer delay nil #'herdr-status--refresh-buffers))))))

(defconst herdr-status--lifecycle-events
  '("created" "finished" "removed" "restarted" "lost" "status")
  "Herdr events that redraw without waiting for typing to settle.")

(defun herdr-status--on-event (&rest _)
  "Schedule a redraw after a herdr lifecycle event."
  (herdr-status-request-refresh))

(defun herdr-status--on-agent-event (_server-key type _data)
  "Schedule a redraw after herdr event TYPE.
A terminal that arrives, ends or changes status redraws at once; any
other change waits for typing to settle."
  (herdr-status-request-refresh (member type herdr-status--lifecycle-events)))

(add-hook 'herdr-agent-event-functions #'herdr-status--on-agent-event)
(add-hook 'herdr-agent-ready-functions #'herdr-status--on-event)
(add-hook 'herdr-agent-reconnect-functions #'herdr-status--on-event)
(add-hook 'herdr-terminal-exit-functions #'herdr-status--on-event)

;;;; Commands

(defun herdr-status--entry-at-point ()
  "Return the agent entry of the section at point."
  (let ((section (magit-current-section)))
    (or (and section
             (memq (oref section type) '(herdr-status-agent))
             (oref section value))
        (user-error "No agent at point"))))

(defun herdr-status-entry-at-point ()
  "Return the agent or terminal entry at point in the dashboard, or nil.
Commands outside the dashboard use this to act on the row at point
instead of prompting."
  (when-let* (((derived-mode-p 'herdr-status-mode))
              (section (magit-current-section))
              ((memq (oref section type)
                     '(herdr-status-agent herdr-status-terminal))))
    (oref section value)))

(defun herdr-status--attachable-at-point ()
  "Return the agent or terminal entry of the section at point."
  (or (herdr-status-entry-at-point)
      (user-error "No agent or terminal at point")))

(defun herdr-status-target-at-point ()
  "Return the composite target of the dashboard agent at point, or nil.
Commands outside the dashboard use this to act on what it shows instead
of prompting."
  (when-let* (((derived-mode-p 'herdr-status-mode))
              (section (magit-current-section))
              ((eq (oref section type) 'herdr-status-agent)))
    (herdr--entry-target (oref section value))))

(defun herdr-status--target-at-point ()
  "Return the composite target of the agent at point."
  (or (herdr--entry-target (herdr-status--entry-at-point))
      (user-error "The agent at point has no terminal")))

(defun herdr-status-visit (&optional focus)
  "Show whatever the section at point stands for.
An agent or terminal is attached when nothing shows it yet.

FOCUS, the prefix argument, goes through `herdr-agent-switch' instead."
  (interactive "P")
  (if focus
      (herdr-agent-switch (herdr-status--target-at-point))
    (herdr-visit (herdr-status--attachable-at-point))))

(defun herdr-status-mouse-visit (event)
  "Show whatever the row clicked with EVENT stands for, as `RET' would."
  (interactive "e")
  (mouse-set-point event)
  (herdr-status-visit))

(defun herdr-status-mouse-toggle-section (event)
  "Toggle the section double-clicked with EVENT unless its row is a link.
The first click of a double-click on a row has visited it already."
  (interactive "e")
  (unless (mouse-on-link-p (event-start event))
    (magit-mouse-toggle-section event)))

(defun herdr-status-visit-other-window ()
  "Show the agent at point in another window."
  (interactive)
  (let ((display-buffer-overriding-action
         '(display-buffer-use-some-window (inhibit-same-window . t))))
    (herdr-status-visit)))

(defun herdr-status-switch-agents ()
  "Return the running agents a switch reads from.
A dashboard offers the agents it shows, so its filters and scope narrow
the prompt to what is on screen; anywhere else offers every agent the
core reports."
  (herdr-status--agents (herdr-entries-in-scope)))

(defcustom herdr-read-agent-name-width 0.4
  "How much of the frame an agent's name may take while one is read.
A float is that share of the frame, an integer that many columns, and
either way the names take only what the longest of them needs.  What is
left over is cut, so the columns saying where an agent works stay in
view however an agent was named."
  :type '(choice (float :tag "Share of the frame")
                 (natnum :tag "Columns"))
  :group 'herdr-status)

(defun herdr-status--agent-place (entry)
  "Return where ENTRY works, as its project, or PROJECT:CHECKOUT.
A linked worktree carries its repository's name as well as its own, so
two checkouts of one project read apart; anything else is its own name."
  (when-let* ((directory (herdr-entry-directory entry))
              (own (file-name-nondirectory
                    (directory-file-name (expand-file-name directory)))))
    (let ((project (herdr-directory-project directory)))
      (if (and project (not (equal project own)))
          (concat project ":" own)
        (or project own)))))

(defun herdr-status--read-agent-width (entries)
  "Return the columns ENTRIES' names may take while one is read."
  (let ((ceiling (if (floatp herdr-read-agent-name-width)
                     (max 12 (round (* (frame-width) herdr-read-agent-name-width)))
                   herdr-read-agent-name-width)))
    (min ceiling (herdr-status--width entries #'herdr--entry-label 8))))

(defun herdr-status--shown-faces (string)
  "Return STRING with its `font-lock-face' properties restated as `face'.
The dashboard's columns are drawn for a font-locked buffer, and the
minibuffer renders `face' while ignoring the other, so a row reused
there arrives colourless without this."
  (let ((shown (copy-sequence string))
        (position 0))
    (while (< position (length shown))
      (let ((next (or (next-single-property-change position 'font-lock-face shown)
                      (length shown)))
            (face (get-text-property position 'font-lock-face shown)))
        (when face (put-text-property position next 'face face shown))
        (setq position next)))
    shown))

(defun herdr-status--read-agent-affixation (entries)
  "Return the function drawing one of ENTRIES as a row to pick from.
It is called with a candidate and its entry and answers with the name to
show, what goes before it and what goes after.  The state leads, the
name is cut to the width the longest one is allowed, and the harness,
branch, terminal and working directory follow it in columns."
  (let ((name (herdr-status--read-agent-width entries))
        (harness (herdr-status--width entries
                                      (lambda (entry) (alist-get 'agent entry)) 6))
        (branch (herdr-status--width entries #'herdr-status--branch 0))
        (terminal (herdr-status--width entries #'herdr-status-column-terminal 0)))
    (lambda (candidate entry)
      (let ((shown (truncate-string-to-width candidate name nil nil t)))
        (list
         shown
         (herdr-status--shown-faces
          (concat (herdr-status--attached-column entry)
                  (herdr-status--state-column entry) " "))
         (herdr-status--shown-faces
          (concat
           (make-string (max 2 (- (+ name 2) (string-width shown))) ?\s)
           (string-join
            (delq nil
                  (list (herdr-status--harness-column entry harness)
                        (when (> branch 0)
                          (propertize (herdr-status--pad
                                       (herdr-status--branch entry) branch)
                                      'font-lock-face 'herdr-status-meta))
                        (when (> terminal 0)
                          (propertize (herdr-status--pad
                                       (herdr-status-column-terminal entry) terminal)
                                      'font-lock-face 'herdr-status-meta))
                        (when-let* ((place (herdr-status--agent-place entry)))
                          (propertize place 'font-lock-face 'herdr-status-path))))
            "  "))))))))

;;;###autoload
(defun herdr-status-switch (entry &optional focus)
  "Show the running agent ENTRY, read with completion.
FOCUS, the prefix argument, goes through `herdr-agent-switch' instead,
the way it does for `herdr-status-visit'."
  (interactive (list (herdr-read-agent "Switch to agent: ")
                     current-prefix-arg))
  (if focus
      (herdr-agent-switch (herdr--entry-target entry))
    (herdr-visit entry)))

(defcustom herdr-status-new-harness "claude"
  "Harness a new agent runs when nothing at point names one."
  :type 'string
  :group 'herdr-status)

(defun herdr-status--new-harness ()
  "Return the harness a new agent runs without being asked for one.
The row at point names one; away from a row `herdr-status-new-harness'
does."
  (or (alist-get 'agent (herdr-status-entry-at-point))
      herdr-status-new-harness))

(defun herdr-status--new-workspace ()
  "Return the workspace label a new terminal from point is started under.
The row at point names its own; away from a row a workspace dashboard
names its workspace, and elsewhere the directory decides."
  (or (alist-get 'workspace_id (herdr-status-entry-at-point))
      herdr-status--workspace))

(defun herdr-status--new-agent-root ()
  "Return the directory a new agent from point works in.
The row at point names its own; away from a row the dashboard's project
scope answers."
  (or (when-let* ((entry (herdr-status-entry-at-point)))
        (herdr-entry-directory entry))
      herdr-status--project-root
      default-directory))

(defun herdr-status--worktrees (directory)
  "Return the checkouts of the repository DIRECTORY belongs to.
Outside a repository there are none."
  (when (file-accessible-directory-p directory)
    (let ((default-directory (file-name-as-directory directory)))
      (with-temp-buffer
        (when (eq 0 (ignore-errors
                      (process-file "git" nil t nil "worktree" "list" "--porcelain")))
          (goto-char (point-min))
          (let (trees)
            (while (re-search-forward "^worktree \\(.+\\)$" nil t)
              (push (file-name-as-directory (match-string 1)) trees))
            (nreverse trees)))))))

(defun herdr-status-read-worktree (directory)
  "Read the directory a new agent works in, offering DIRECTORY's worktrees.
DIRECTORY is the default, and any other directory may be typed."
  (let ((default (file-name-as-directory (expand-file-name directory))))
    (expand-file-name
     (completing-read (format "Worktree (default %s): "
                              (abbreviate-file-name default))
                      (mapcar #'abbreviate-file-name
                              (herdr-status--worktrees default))
                      nil nil nil nil (abbreviate-file-name default)))))

(defun herdr-status-new-agent (&optional kind root args resume name env)
  "Start KIND in a new herdr-core terminal, and return its agent session.
The row at point says which directory to work in and which workspace
the terminal is labelled with; away from a row the dashboard's own
scope answers.  ROOT works elsewhere instead, and ARGS follow KIND's
start arguments.  Inside a herd's section the agent joins that herd.
KIND defaults to the harness at point, then to
`herdr-status-new-harness'.  RESUME non-nil reads one of KIND's sessions
started in that directory or another worktree of its repository and
resumes it there instead of starting afresh, ARGS following its resume
arguments.  NAME names the agent, and ENV, an alist of variable names
and values, is the environment it runs with over herdr-core's own."
  (interactive)
  (let* ((herd (herdr-herd--section-value 'herdr-status-herd))
         (kind (or kind (herdr-status--new-harness)))
         (root (or root (herdr-status--new-agent-root)))
         (workspace (herdr-status--new-workspace))
         (past (and resume
                    (herdr-agent-read-session-among
                     kind (cl-remove-duplicates
                           (cons root (herdr-status--worktrees root))
                           :test #'herdr-agent--same-directory-p :from-end t))))
         (reference (car past))
         (root (or (cdr past) root))
         (started (if reference
                      (herdr-agent-start-session
                       kind name :project-root root :workspace workspace :wait nil
                       :args (append (herdr-agent--native-args kind 'resume reference)
                                     args)
                       :env env)
                    (herdr-agent-start kind name :project-root root
                                       :workspace workspace :args args :env env
                                       :wait nil))))
    (when herd (herdr-herd-enlist started herd))
    (herdr-status-request-refresh)
    started))

(defun herdr-status-resume (kind)
  "Resume one of KIND's past sessions in a new terminal, read with completion.
The sessions offered are the ones started in the directory the row at
point works in or in any worktree of its repository, and the terminal
opens in the session's own directory as `herdr-status-new-agent' opens
one.
KIND is the harness at point, or read with a prefix argument."
  (interactive
   (list (if current-prefix-arg
             (completing-read "Harness: " (mapcar #'car herdr-agent-harnesses)
                              nil t nil nil (herdr-status--new-harness))
           (herdr-status--new-harness))))
  (herdr-status-new-agent kind nil nil t))

(defun herdr-status-new-agent-of-harness (kind root)
  "Start the harness KIND in a new terminal working in ROOT, both read.
ROOT is offered among the worktrees of the directory at point."
  (interactive
   (list (completing-read "Harness: " (mapcar #'car herdr-agent-harnesses)
                          nil t nil nil (herdr-status--new-harness))
         (herdr-status-read-worktree (herdr-status--new-agent-root))))
  (herdr-status-new-agent kind root))

(defun herdr-status-new-terminal (&optional root)
  "Start the user's shell in a new herdr-core terminal working in ROOT.
ROOT defaults to the directory a new agent from point works in, and the
terminal is labelled with the workspace a new agent would be."
  (interactive)
  (let ((root (or root (herdr-status--new-agent-root))))
    (herdr-api-terminal-run
     :cwd root :no-parent t
     :labels `((ws . ,(or (herdr-status--new-workspace)
                          (herdr-workspace-label root)))))
    (herdr-status-request-refresh)))

(defun herdr-status--in-terminals-p ()
  "Return non-nil when point is in the section of terminals running no agent."
  (let ((section (magit-current-section)))
    (while (and section (not (eq (oref section type) 'herdr-status-terminals)))
      (setq section (oref section parent)))
    section))

(defun herdr-status-new ()
  "Open a terminal in the section of terminals, and start an agent elsewhere.
See `herdr-status-new-terminal' and `herdr-status-new-agent'."
  (interactive)
  (call-interactively (if (herdr-status--in-terminals-p)
                          #'herdr-status-new-terminal
                        #'herdr-status-new-agent)))

(defun herdr-status-new-choosing ()
  "As `herdr-status-new', reading the worktree of a terminal.
An agent is set up in `herdr-status-new-menu' instead."
  (interactive)
  (if (herdr-status--in-terminals-p)
      (herdr-status-new-terminal
       (herdr-status-read-worktree (herdr-status--new-agent-root)))
    (call-interactively #'herdr-status-new-menu)))

(defun herdr-status--env-alist (assignments)
  "Return ASSIGNMENTS, strings of the form NAME=VALUE, as an alist.
A VALUE may be empty, which leaves NAME set and empty."
  (mapcar (lambda (assignment)
            (pcase (string-search "=" assignment)
              ('nil (user-error "Not NAME=VALUE: %s" assignment))
              (0 (user-error "No variable name: %s" assignment))
              (index (cons (intern (substring assignment 0 index))
                           (substring assignment (1+ index))))))
          assignments))

;;;; New-agent menu

(defconst herdr-status--new-menu-values-key 'herdr-status-new-menu-harnesses
  "Key in `transient-values' under which each harness's launch is saved.")

(defvar herdr-status--new-menu-set nil
  "Launch configurations set for this session, keyed by harness.
Each is a plist of the harness's own `:args', `:env' and `:extra'.")

(defvar herdr-status--harness-candidates (make-hash-table :test #'equal)
  "Values offered for a harness's flags, gathered once per opening of the menu.")

(defun herdr-status--new-menu-config (kind)
  "Return KIND's launch configuration: the one set this session, else saved."
  (or (cdr (assoc kind herdr-status--new-menu-set))
      (cdr (assoc kind (alist-get herdr-status--new-menu-values-key
                                  transient-values)))))

(defun herdr-status--new-menu-scope ()
  "Return the launch the new-agent menu starts from, as point suggests.
It is a plist of `:harness', `:name', the worktree as `:root', `:env'
and the free-form `:extra' flags."
  (let* ((kind (herdr-status--new-harness))
         (config (herdr-status--new-menu-config kind)))
    (list :harness kind :name nil :root (herdr-status--new-agent-root)
          :env (plist-get config :env) :extra (plist-get config :extra))))

(defun herdr-status--new-menu-launch ()
  "Return the launch the open new-agent menu describes."
  (oref transient--prefix scope))

(defun herdr-status--new-menu-put (property value)
  "Set PROPERTY of the open new-agent menu's launch to VALUE."
  (oset transient--prefix scope
        (plist-put (copy-sequence (herdr-status--new-menu-launch)) property value)))

(defun herdr-status--new-menu-current-config ()
  "Return the open new-agent menu's configuration of its harness."
  (let ((launch (herdr-status--new-menu-launch)))
    (list :args (transient-get-value)
          :env (plist-get launch :env)
          :extra (plist-get launch :extra))))

(defun herdr-status--new-menu-take-up (kind)
  "Take up KIND's launch configuration in the open new-agent menu."
  (let ((config (herdr-status--new-menu-config kind)))
    (herdr-status--new-menu-put :env (plist-get config :env))
    (herdr-status--new-menu-put :extra (plist-get config :extra))
    (transient-prefix-set (plist-get config :args))))

(defclass herdr-status--new-menu-prefix (transient-prefix) ()
  "The new-agent menu, whose value is set and saved per harness.")

(cl-defmethod transient-init-value ((obj herdr-status--new-menu-prefix))
  "Set OBJ's value to the flags its harness was last set or saved with."
  (oset obj value (plist-get (herdr-status--new-menu-config
                              (plist-get (oref obj scope) :harness))
                             :args)))

(cl-defmethod transient-set-value ((obj herdr-status--new-menu-prefix))
  "Set OBJ's configuration of its harness for this session."
  (setf (alist-get (plist-get (oref obj scope) :harness)
                   herdr-status--new-menu-set nil nil #'equal)
        (herdr-status--new-menu-current-config)))

(cl-defmethod transient-save-value ((obj herdr-status--new-menu-prefix))
  "Save OBJ's configuration of its harness for later sessions too."
  (let ((kind (plist-get (oref obj scope) :harness))
        (config (herdr-status--new-menu-current-config)))
    (setf (alist-get kind herdr-status--new-menu-set nil nil #'equal) config)
    (setf (alist-get kind (alist-get herdr-status--new-menu-values-key
                                     transient-values)
                     nil nil #'equal)
          config)
    (transient-save-values)))

(cl-defmethod transient-reset-value ((obj herdr-status--new-menu-prefix))
  "Forget the configuration set and saved for OBJ's harness."
  (let ((kind (plist-get (oref obj scope) :harness)))
    (setf (alist-get kind herdr-status--new-menu-set nil 'remove #'equal) nil)
    (setf (alist-get kind (alist-get herdr-status--new-menu-values-key
                                     transient-values)
                     nil 'remove #'equal)
          nil)
    (transient-save-values)
    (herdr-status--new-menu-take-up kind)))

(defclass herdr-status--launch-variable (transient-variable)
  ((always-read :initform t)
   (formatter :initarg :formatter :initform nil))
  "An infix of the new-agent menu that sets one property of its launch.
`variable' names the property.  With `choices', the key cycles through
them, and `reader' reads a choice under a prefix argument.")

(cl-defmethod transient-init-value ((obj herdr-status--launch-variable))
  "Set OBJ's value from the open menu's launch."
  (oset obj value (plist-get (herdr-status--new-menu-launch) (oref obj variable))))

(defun herdr-status--launch-choices (obj)
  "Return the choices of the launch variable OBJ."
  (let ((choices (oref obj choices)))
    (if (functionp choices) (funcall choices) choices)))

(cl-defmethod transient-infix-read ((obj herdr-status--launch-variable))
  "Cycle OBJ to its next choice, or read its value with its reader."
  (let ((choices (herdr-status--launch-choices obj)))
    (if (and choices (not (or transient-prefer-reading-value current-prefix-arg)))
        (or (cadr (member (oref obj value) choices)) (car choices))
      (funcall (oref obj reader) (transient-prompt obj) nil nil))))

(cl-defmethod transient-infix-set ((obj herdr-status--launch-variable) value)
  "Set OBJ to VALUE in the open menu's launch.
A new harness brings its own configuration with it."
  (oset obj value value)
  (herdr-status--new-menu-put (oref obj variable) value)
  (when (eq (oref obj variable) :harness)
    (herdr-status--new-menu-take-up value)))

(cl-defmethod transient-format-value ((obj herdr-status--launch-variable))
  "Show OBJ's value, or all its choices with the chosen one lit."
  (let ((value (oref obj value))
        (choices (herdr-status--launch-choices obj))
        (bar (propertize "|" 'face 'transient-inactive-value)))
    (cond (choices
           (concat (propertize "[" 'face 'transient-inactive-value)
                   (mapconcat (lambda (choice)
                                (propertize choice 'face
                                            (if (equal choice value)
                                                'transient-value
                                              'transient-inactive-value)))
                              choices bar)
                   (propertize "]" 'face 'transient-inactive-value)))
          (value
           (propertize (funcall (or (oref obj formatter) #'identity) value)
                       'face 'transient-value))
          (t (propertize "unset" 'face 'transient-inactive-value)))))

(defun herdr-status--harness-kinds ()
  "Return the kinds of the registered harnesses."
  (mapcar #'car herdr-agent-harnesses))

(defun herdr-status--format-env (env)
  "Return the environment alist ENV as NAME=VALUE words."
  (mapconcat (lambda (cell) (format "%s=%s" (car cell) (cdr cell))) env " "))

(defun herdr-status--read-launch-harness (prompt _initial _history)
  "Read a harness with PROMPT."
  (completing-read prompt (herdr-status--harness-kinds) nil t nil nil
                   (plist-get (herdr-status--new-menu-launch) :harness)))

(defun herdr-status--read-launch-name (prompt _initial _history)
  "Read an agent name with PROMPT; an empty one leaves the name to herdr."
  (let ((name (read-string prompt (plist-get (herdr-status--new-menu-launch) :name))))
    (unless (string-blank-p name) name)))

(defun herdr-status--read-launch-worktree (_prompt _initial _history)
  "Read the worktree the agent works in."
  (herdr-status-read-worktree (plist-get (herdr-status--new-menu-launch) :root)))

(defun herdr-status--read-launch-env (prompt _initial _history)
  "Read NAME=VALUE assignments with PROMPT, separated by commas."
  (herdr-status--env-alist
   (completing-read-multiple
    prompt nil nil nil
    (string-join (mapcar (lambda (cell) (format "%s=%s" (car cell) (cdr cell)))
                         (plist-get (herdr-status--new-menu-launch) :env))
                 ","))))

(defun herdr-status--read-launch-extra (prompt _initial _history)
  "Read free-form flags with PROMPT, split as a shell would split them."
  (let ((extra (read-string prompt (plist-get (herdr-status--new-menu-launch) :extra))))
    (unless (string-blank-p extra) extra)))

(transient-define-infix herdr-status-new-menu:harness ()
  :class 'herdr-status--launch-variable
  :variable :harness
  :description "harness"
  :choices #'herdr-status--harness-kinds
  :reader #'herdr-status--read-launch-harness
  :prompt "Harness: ")

(transient-define-infix herdr-status-new-menu:name ()
  :class 'herdr-status--launch-variable
  :variable :name
  :description "name"
  :reader #'herdr-status--read-launch-name
  :prompt "Agent name: ")

(transient-define-infix herdr-status-new-menu:worktree ()
  :class 'herdr-status--launch-variable
  :variable :root
  :description "worktree"
  :formatter #'abbreviate-file-name
  :reader #'herdr-status--read-launch-worktree)

(transient-define-infix herdr-status-new-menu:env ()
  :class 'herdr-status--launch-variable
  :variable :env
  :description "env"
  :formatter #'herdr-status--format-env
  :reader #'herdr-status--read-launch-env
  :prompt "NAME=VALUE: ")

(transient-define-infix herdr-status-new-menu:extra ()
  :class 'herdr-status--launch-variable
  :variable :extra
  :description "extra flags"
  :reader #'herdr-status--read-launch-extra
  :prompt "Extra flags: ")

(defun herdr-status--read-harness-value (prompt initial history)
  "Read the value of a harness flag with PROMPT, INITIAL and HISTORY.
The harness's `:candidates' for the flag are offered, and any other
value may be typed."
  (let* ((launch (herdr-status--new-menu-launch))
         (kind (plist-get launch :harness))
         (argument (oref (transient-suffix-object) argument))
         (source (cdr (assoc argument (plist-get (herdr-agent--harness kind t)
                                                 :candidates))))
         (candidates (with-memoization
                         (gethash (cons kind argument) herdr-status--harness-candidates)
                       (and source (ignore-errors
                                     (funcall source (plist-get launch :root)))))))
    (completing-read prompt candidates nil nil initial history)))

(defun herdr-status--flag-prompt (description)
  "Return the prompt reading a flag described as DESCRIPTION."
  (concat (upcase (substring description 0 1)) (substring description 1) ": "))

(defun herdr-status--harness-flag-spec (spec candidates)
  "Return the infix SPEC, prompting by its description.
SPEC is (KEY DESCRIPTION ARGUMENT . PROPERTIES).  Where CANDIDATES, a
map of arguments to the functions returning the values they offer, has
its argument, its value is read with completion."
  (pcase-let* ((`(,key ,description ,argument . ,properties) spec))
    (append (list key description argument)
            properties
            (unless (plist-member properties :prompt)
              (list :prompt (herdr-status--flag-prompt description)))
            (and (assoc argument candidates)
                 (not (plist-member properties :reader))
                 (list :reader #'herdr-status--read-harness-value)))))

(defun herdr-status--new-menu-flags (_children)
  "Return the infixes of the chosen harness's `:flags'."
  (when-let* ((descriptor (herdr-agent--harness
                           (plist-get (herdr-status--new-menu-launch) :harness) t))
              (flags (plist-get descriptor :flags)))
    (transient-parse-suffixes
     'herdr-status-new-menu
     (mapcar (lambda (spec)
               (herdr-status--harness-flag-spec spec (plist-get descriptor :candidates)))
             flags))))

(defun herdr-status--new-menu-flags-description ()
  "Return the heading of the chosen harness's flags."
  (let ((kind (plist-get (herdr-status--new-menu-launch) :harness)))
    (or (plist-get (herdr-agent--harness kind t) :label) kind)))

(defun herdr-status--launch (launch args resume)
  "Start LAUNCH with the harness's own ARGS, resuming when RESUME is non-nil.
LAUNCH is a plist of `:harness', `:name', `:root', `:env' and `:extra'."
  (herdr-status-new-agent
   (plist-get launch :harness) (plist-get launch :root)
   (append args (and-let* ((extra (plist-get launch :extra)))
                  (split-string-shell-command extra)))
   resume (plist-get launch :name) (plist-get launch :env)))

(defun herdr-status-new-menu-start (launch args)
  "Start the agent LAUNCH describes, with the harness's own ARGS.
LAUNCH is as in `herdr-status--launch'."
  (interactive (list (transient-scope 'herdr-status-new-menu)
                     (transient-args 'herdr-status-new-menu)))
  (herdr-status--launch launch args nil))

(defun herdr-status-new-menu-resume (launch args)
  "Resume a past session as LAUNCH describes, with the harness's own ARGS.
LAUNCH is as in `herdr-status--launch'."
  (interactive (list (transient-scope 'herdr-status-new-menu)
                     (transient-args 'herdr-status-new-menu)))
  (herdr-status--launch launch args t))

;;;###autoload (autoload 'herdr-status-new-menu "herdr-status" nil t)
(transient-define-prefix herdr-status-new-menu ()
  "Set up a new agent: its harness, the harness's flags, and its environment.
The harness starts as the one at point and cycles on its key; another
harness shows its own `:flags' from `herdr-agent-harnesses', offering
its `:candidates'.  The worktree starts as the directory at point.  Each
environment entry is NAME=VALUE, where an empty VALUE leaves NAME empty,
as `ANTHROPIC_BASE_URL=' does.  Extra flags are split as a shell would.
`transient-set' sets, and `transient-save' saves, the flags, environment
and extra flags of the chosen harness, which it starts from the next
time."
  :class 'herdr-status--new-menu-prefix
  :refresh-suffixes t
  ["Agent"
   ("-h" herdr-status-new-menu:harness)
   ("-n" herdr-status-new-menu:name)
   ("-w" herdr-status-new-menu:worktree)
   ("-e" herdr-status-new-menu:env)
   ("-x" herdr-status-new-menu:extra)]
  [:class transient-column
          :description herdr-status--new-menu-flags-description
          :setup-children herdr-status--new-menu-flags]
  ["Launch"
   ("n" "new" herdr-status-new-menu-start)
   ("N" "new" herdr-status-new-menu-start)
   ("r" "resume a past session" herdr-status-new-menu-resume)]
  (interactive)
  (clrhash herdr-status--harness-candidates)
  (transient-setup 'herdr-status-new-menu nil nil
                   :scope (herdr-status--new-menu-scope)))

(defcustom herdr-status-rename-prefill t
  "Whether `herdr-status-rename' starts from what is renamed is called now.
An agent's name is offered as its title, and a terminal's name as it is.
An agent without a name is offered one either way."
  :type 'boolean
  :group 'herdr-status)

(defun herdr-status-rename (name &optional entry)
  "Rename what point stands for to NAME, or ENTRY when one is given.
An agent has a name of its own, which herdr's agent API sets; one that
has none is offered what `herdr-agent-name-function' gives it.  A plain
terminal gets the `name' label its row reads by.
`herdr-status-rename-prefill' says whether the current one is offered."
  (interactive
   (let ((entry (herdr-status--attachable-at-point)))
     (list (if (alist-get 'agent entry)
               (read-string "Agent name: "
                            (if (alist-get 'name entry)
                                (and herdr-status-rename-prefill
                                     (herdr-agent-entry-title entry))
                              (herdr-agent-title (herdr-agent-offered-name entry))))
             (read-string "Terminal name: "
                          (and herdr-status-rename-prefill
                               (alist-get 'name entry))))
           entry)))
  (let ((entry (or entry (herdr-status--attachable-at-point))))
    (if (alist-get 'agent entry)
        (herdr-agent-rename (herdr--entry-target entry) name)
      (herdr-api-terminal-label `((name . ,name)) (alist-get 'terminal_id entry))))
  (herdr-status-refresh))

(defun herdr-status-rename-afresh (name &optional entry)
  "Rename the agent at point, or ENTRY, to NAME, offered afresh.
The name offered is the one `herdr-agent-name-function' gives the agent
now, whatever it is called already."
  (interactive
   (let ((entry (herdr-status--attachable-at-point)))
     (unless (alist-get 'agent entry)
       (user-error "No agent at point"))
     (list (read-string "Agent name: "
                        (herdr-agent-title (herdr-agent-offered-name entry)))
           entry)))
  (herdr-status-rename name entry))

(defun herdr-status--region-values (types)
  "Return the values of the TYPES sections the active region shows, or nil.
A line inside such a section counts for the section; a line a collapsed
section hides counts for nothing."
  (when (use-region-p)
    (let ((end (region-end))
          (values nil))
      (save-excursion
        (goto-char (region-beginning))
        (forward-line 0)
        (while (< (point) end)
          (unless (invisible-p (point))
            (let ((section (magit-section-at)))
              (while (and section (not (memq (oref section type) types)))
                (setq section (oref section parent)))
              (when section
                (cl-pushnew (oref section value) values :test #'eq))))
          (unless (zerop (forward-line 1))
            (goto-char end))))
      (nreverse values))))

(defun herdr-status--agents-at-point ()
  "Return the agent entries of the region, or the one at point."
  (or (herdr-status--region-values '(herdr-status-agent))
      (list (herdr-status--entry-at-point))))

(defun herdr-status--attachables-at-point ()
  "Return the agent or terminal entries of the region, or the one at point."
  (or (herdr-status--region-values '(herdr-status-agent herdr-status-terminal))
      (list (herdr-status--attachable-at-point))))

(defun herdr-status--labels (entries)
  "Return the labels of ENTRIES joined for a question or a message."
  (mapconcat (lambda (entry)
               (or (herdr--entry-label entry) (alist-get 'terminal_id entry)))
             entries ", "))

(defun herdr-status--attachment (entry)
  "Return the Emacs session attached to the agent ENTRY, or nil."
  (when-let* ((target (herdr--entry-target entry)))
    (ignore-error user-error
      (herdr-agent-resolve-session target))))

(defun herdr-status-close-terminal ()
  "Close the terminal at point, or those of the region, after confirmation.
An agent in that terminal goes with it; `herdr-status-stop' is the same
close said from the agent's side, and `herdr-status-detach' is the one
that lets go without closing anything."
  (interactive)
  (let* ((entries (herdr-status--attachables-at-point))
         (labels (herdr-status--labels entries))
         (noun (if (cdr entries) "terminals" "terminal")))
    (when (yes-or-no-p (format "Close %s %s? " noun labels))
      (dolist (entry entries)
        (if-let* ((session (herdr-status--attachment entry)))
            (herdr-agent-detach session)
          (herdr-status--let-go entry))
        (herdr-agent-close-terminal (alist-get 'terminal_id entry)))
      (deactivate-mark)
      (herdr-status-refresh))))

(defun herdr-status--attachment-at-point ()
  "Return the Emacs session attached to the agent at point, or nil."
  (herdr-status--attachment (herdr-status--entry-at-point)))

(defun herdr-status-stop ()
  "Close the herdr-core terminal of the agent at point, after confirmation.
With an active region, close those of every agent it shows.  Emacs
lets go of the terminal and its buffer first, so the two go together;
`herdr-status-detach' is the one that leaves the terminal running.
Where no agent but a plain terminal is meant, it is closed as
`herdr-status-close-terminal' does."
  (interactive)
  (if (not (if (use-region-p)
               (herdr-status--region-values '(herdr-status-agent))
             (herdr-status-target-at-point)))
      (herdr-status-close-terminal)
    (herdr-status--stop-agents)))

(defun herdr-status--stop-agents ()
  "Stop the agents of the region, or the one at point, after confirmation."
  (let* ((entries (herdr-status--agents-at-point))
         (labels (herdr-status--labels entries)))
    (when (yes-or-no-p (format "Stop %s? " labels))
      (dolist (entry entries)
        (when-let* ((session (herdr-status--attachment entry)))
          (herdr-agent-detach session))
        (herdr-agent-stop (herdr--entry-target entry)))
      (deactivate-mark)
      (herdr-status-refresh))))

(defun herdr-status-restart ()
  "Restart the agent at point in a fresh terminal, resuming its conversation.
Its terminal closes, and its harness resumes the same session in a new
terminal, in the same directory and workspace and under the same name;
an agent in a herd rejoins it there."
  (interactive)
  (let* ((entry (herdr-status--entry-at-point))
         (label (herdr--entry-label entry))
         (herd (herdr-herd-of-entry entry)))
    (unless (herdr-status--resume-reference entry)
      (user-error "%s reports no session to resume" label))
    (when (yes-or-no-p (format "Restart %s? " label))
      (let ((started (herdr-status--relaunch entry)))
        (when herd (herdr-herd-enlist started herd)))
      (herdr-status-refresh))))

(defun herdr-status-branch ()
  "Branch the conversation of the agent at point into a new agent.
Its harness copies the conversation into a session of its own and
resumes the copy in a new terminal, in the same directory and
workspace, while the agent at point runs on; a branch of an agent in
a herd joins that herd.  The branch goes by `herdr-agent-branch-title'
until it is renamed.  Return the started agent session."
  (interactive)
  (let* ((entry (herdr-status--entry-at-point))
         (label (herdr--entry-label entry))
         (kind (alist-get 'agent entry))
         (reference (herdr-status--resume-reference entry))
         (herd (herdr-herd-of-entry entry)))
    (unless (assq 'branch (plist-get (herdr-agent--harness kind t) :arguments))
      (user-error "%s cannot branch a conversation" (or kind label)))
    (unless reference
      (user-error "%s reports no session to branch" label))
    (let ((started (herdr-agent-start-session
                    kind (herdr-agent-name-slug (herdr-agent-branch-title label))
                    :project-root (herdr-entry-directory entry)
                    :workspace (alist-get 'workspace_id entry)
                    :args (herdr-agent--native-args kind 'branch reference)
                    :wait nil)))
      (ignore-error herdr-error
        (herdr-agent-mark-branch started label))
      (when herd (herdr-herd-enlist started herd))
      (herdr-status-request-refresh)
      started)))

(defun herdr-status--resume-reference (entry)
  "Return the reference ENTRY's harness resumes its conversation by, or nil."
  (alist-get 'value (alist-get 'agent_session entry)))

(defun herdr-status--relaunch (entry)
  "Close the agent ENTRY's terminal and resume its conversation in a new one.
Emacs lets go of the agent first.  The new terminal works in the same
directory and workspace under the same name.  Returns the started agent
session."
  (let ((kind (alist-get 'agent entry)))
    (when-let* ((attached (herdr-status--attachment entry)))
      (herdr-agent-detach attached))
    (herdr-agent-stop (herdr--entry-target entry))
    (herdr-agent-start-session
     kind (alist-get 'name entry)
     :project-root (herdr-entry-directory entry)
     :workspace (alist-get 'workspace_id entry)
     :args (herdr-agent--native-args kind 'resume
                                     (herdr-status--resume-reference entry))
     :wait nil)))

(defun herdr-status--let-go (entry)
  "Let go of the agent or terminal ENTRY, returning non-nil when Emacs held it."
  (when-let* ((target (herdr--entry-target entry)))
    (herdr-agent-let-go target)))

(defun herdr-status-detach ()
  "Let go of the agent or terminal at point, or those of the region.
Emacs releases the terminal and its buffer; the terminal carries on, and
attaching again picks it back up.  A buffer showing the terminal goes
as well when no Emacs session holds it."
  (interactive)
  (let* ((entries (herdr-status--attachables-at-point))
         (held (seq-filter #'herdr-status--let-go entries)))
    (deactivate-mark)
    (if (not held)
        (message "Emacs holds no attachment to %s" (herdr-status--labels entries))
      (herdr-status-refresh))))

(defun herdr-status-add-filter (name)
  "Add the filter registered as NAME."
  (interactive
   (list (intern (completing-read
                  "Filter: "
                  (mapcar #'car herdr-status-predicates) nil t))))
  (herdr-status--push-filter name))

(defun herdr-status-remove-filter (name)
  "Drop the active filter called NAME, a symbol, or the field filter NAME."
  (interactive
   (let ((names (append (mapcar #'car herdr-status--field-filters)
                        (mapcar (lambda (filter) (symbol-name (car filter)))
                                herdr-status--filters))))
     (let ((name (completing-read "Drop filter: " names nil t)))
       (list (if (assoc name herdr-status--field-filters) name (intern name))))))
  (setq herdr-status--filters (assq-delete-all name herdr-status--filters)
        herdr-status--field-filters (seq-remove (lambda (filter)
                                                  (equal (car filter) name))
                                                herdr-status--field-filters))
  (herdr-status-refresh))

(defun herdr-status-clear-filters ()
  "Drop every active filter."
  (interactive)
  (setq herdr-status--filters nil
        herdr-status--field-filters nil)
  (herdr-status-refresh))

(defun herdr-status--apply-filters (chosen)
  "Filter the agent list by CHOSEN, the filter menu's choice.
A field holds the values it keeps; a named filter of
`herdr-status-predicates' already active keeps its predicate, and one
newly chosen builds it."
  (let (filters fields)
    (pcase-dolist (`(,name . ,value) chosen)
      (if (stringp name)
          (push (cons name value) fields)
        (when-let* ((filter
                     (or (assq name herdr-status--filters)
                         (when-let* ((predicate
                                      (funcall (alist-get name herdr-status-predicates))))
                           (cons name predicate)))))
          (push filter filters))))
    (setq herdr-status--filters filters
          herdr-status--field-filters (nreverse fields))
    (herdr-status-refresh)))

;;;###autoload
(defun herdr-status-filter ()
  "Choose what the agent list keeps, applying it at once.
Each field of `herdr-status-groups' keeps the values read for it, and
each filter of `herdr-status-predicates' turns on and off."
  (interactive)
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (herdr-status-choose
   (list (cons "Fields" (mapcar (lambda (group)
                                  (cons (car group) #'herdr-status--read-field-values))
                                herdr-status-groups))
         (cons "Filters" (mapcar #'car herdr-status-predicates)))
   (append (copy-alist herdr-status--field-filters)
           (mapcar (lambda (filter) (cons (car filter) t))
                   (reverse herdr-status--filters)))
   #'herdr-status--apply-filters))

(defun herdr-status-sort-by (column)
  "Order the agent list by COLUMN, reversing it when it already sorts by it."
  (interactive
   (list (completing-read "Sort by: " (mapcar #'car herdr-status-sorts)
                          nil t)))
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (setq-local herdr-status--sort
              (if (equal (car-safe herdr-status--sort) (list column))
                  (cons (list column) (not (cdr herdr-status--sort)))
                (cons (list column) nil)))
  (herdr-status-refresh))

(defun herdr-status-group-by (unit)
  "Group the agent list by UNIT and draw the groups."
  (interactive
   (list (completing-read "Group by: " (mapcar #'car herdr-status-groups)
                          nil t nil nil (herdr-status-group-unit))))
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (unless (assoc unit herdr-status-groups)
    (user-error "No herdr status group unit named %s" unit))
  (setq-local herdr-status--group-unit unit
              herdr-status--grouping t)
  (herdr-status-refresh))

(defun herdr-status-toggle-grouping ()
  "Draw the agent list in groups, or as the one flat list it is otherwise."
  (interactive)
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (setq-local herdr-status--grouping (not herdr-status--grouping))
  (herdr-status-refresh))

(defun herdr-status-sort-reverse ()
  "Turn the agent list's order around."
  (interactive)
  (unless herdr-status--sort
    (user-error "The agent list is in herdr's own order"))
  (setq-local herdr-status--sort (cons (car herdr-status--sort)
                                       (not (cdr herdr-status--sort))))
  (herdr-status-refresh))

(defun herdr-status-sort-clear ()
  "Return the agent list to the order herdr reports."
  (interactive)
  (setq-local herdr-status--sort nil)
  (herdr-status-refresh))

;;;###autoload
(defun herdr-status-sort ()
  "Choose the columns the agent list is ordered by, applying them at once.
The columns order in the sequence they are chosen, each one ordering what
the ones before it leave tied."
  (interactive)
  (unless (derived-mode-p 'herdr-status-mode)
    (user-error "Not a herdr status buffer"))
  (herdr-status-choose
   (list (cons "Order by" (mapcar #'car herdr-status-sorts))
         (list "Direction" 'reverse))
   (append (mapcar (lambda (column) (cons column t)) (car herdr-status--sort))
           (and (cdr herdr-status--sort) '((reverse . t))))
   (lambda (chosen)
     (let ((columns (seq-filter #'stringp (mapcar #'car chosen))))
       (setq-local herdr-status--sort
                   (and columns (cons columns (and (assq 'reverse chosen) t))))
       (herdr-status-refresh)))
   :ordered t))

(defun herdr-status--details-description ()
  "Return the label of the detail toggle, carrying its state."
  (format "details (%s)" (if herdr-status-show-details "on" "off")))

;;;###autoload
(transient-define-prefix herdr-status-dispatch ()
  "Show the herdr dashboard's own keys.
Every suffix here is bound directly in `herdr-status-mode-map' as well."
  [:description
   (lambda () (format "herdr dashboard  ·  %d agents"
                      (length (herdr-status--agents herdr-status--entries))))
   ["Visit"
    ("RET" "visit" herdr-status-visit)
    ("o" "other window" herdr-status-visit-other-window)]
   ["Agent"
    ("n" herdr-status-new
     :description (lambda () (if (herdr-status--in-terminals-p)
                                 "new terminal"
                               (format "new %s" (herdr-status--new-harness)))))
    ("N" "new, choosing harness, flags, env" herdr-status-new-choosing)
    ("r" "resume a past session" herdr-status-resume)
    ("R" "rename" herdr-status-rename)
    ("M-R" "rename afresh" herdr-status-rename-afresh)
    ("d" "detach, terminal runs on" herdr-status-detach)
    ("x" "stop, terminal closes" herdr-status-stop)
    ("X" "restart, resuming in a fresh terminal" herdr-status-restart)
    ("B" "branch into a new agent" herdr-status-branch)]
   ["List"
    ("f" "filter" herdr-status-filter)
    ("O" "sort" herdr-status-sort)
    ("p" herdr-status-toggle-project
     :description (lambda () (if (or herdr-status--project-root
                                     herdr-status--workspace)
                                 "global view"
                               "project view")))
    ("e" "open or close rows" herdr-status-toggle-expanded)
    ("u" herdr-status-toggle-grouping
     :description (lambda () (if herdr-status--grouping "one list" "group")))
    ("U" "group unit" herdr-status-group-by)
    ("c" "columns" herdr-status-columns-menu)
    ("i" herdr-status-toggle-details
     :description herdr-status--details-description)
    ("g" "refresh" herdr-status-refresh)]
   ["Herd"
    ("h" "herds" herdr-herd-dispatch)]
   ["Server"
    ("Z" "restart, terminals run on" herdr-restart-server)
    ("M-Z" "update herdr" herdr-update)]
   ]
  [:class transient-row
          ("?" "close" transient-quit-one)
          ("q" "quit dashboard" herdr-status-quit)])

;;;; Evil

(declare-function evil-define-key* "ext:evil-core" (state keymap key def &rest bindings))
(declare-function evil-make-overriding-map "ext:evil-core" (keymap &optional state copy))
(defvar evil-normal-state-map)
(defvar evil-motion-state-map)

(defconst herdr-status-evil-renames '(("g" . "gr") ("h" . "H"))
  "Dashboard keys that evil's normal state keeps for itself.
Each pair is a key in `herdr-status-mode-map' and the key its command
moves to, leaving evil its `g' prefix and its `h' motion.")

(defun herdr-status--evil-own (key)
  "Return evil's normal-state binding of KEY, a fresh prefix where it is one.
The fresh prefix inherits evil's, so binding into it leaves evil's alone."
  (let ((own (delq nil (list (keymap-lookup evil-normal-state-map key)
                             (keymap-lookup evil-motion-state-map key)))))
    (if (keymapp (car own))
        (let ((prefix (make-sparse-keymap)))
          (set-keymap-parent prefix (make-composed-keymap (seq-filter #'keymapp own)))
          prefix)
      (car own))))

(defun herdr-status-evil-setup ()
  "Put the dashboard's keys ahead of evil's normal state.
Keys other packages add to `herdr-status-mode-map' later take effect
too, since evil consults the keymap itself.  `Z' and `q' are bound in
normal state as well, where a `ZZ' bound for `magit-section-mode' or a
normal-state `quit-window' would win."
  (evil-make-overriding-map herdr-status-mode-map 'normal)
  (dolist (key '("d" "x"))
    (evil-define-key* 'visual herdr-status-mode-map (kbd key)
                      (keymap-lookup herdr-status-mode-map key)))
  (dolist (key '("Z" "q"))
    (evil-define-key* 'normal herdr-status-mode-map (kbd key)
                      (keymap-lookup herdr-status-mode-map key)))
  (pcase-dolist (`(,key . ,_) herdr-status-evil-renames)
    (evil-define-key* 'normal herdr-status-mode-map (kbd key) (herdr-status--evil-own key)))
  (pcase-dolist (`(,key . ,moved) herdr-status-evil-renames)
    (let ((command (keymap-lookup herdr-status-mode-map key)))
      (evil-define-key* 'normal herdr-status-mode-map (kbd moved) command)
      (transient-suffix-put 'herdr-status-dispatch command :key moved))))

(provide 'herdr-status)
;;; herdr-status.el ends here
