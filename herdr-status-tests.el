;;; herdr-status-tests.el --- Tests for herdr-status.el -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:
;;   emacs -Q --batch -L . -l herdr-status-tests.el -f ert-run-tests-batch-and-exit
;;
;; The dashboard is rendered against stubbed snapshots, so no herdr server
;; is needed and no request leaves Emacs.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdr-status)
(require 'herdr-transient)

(defvar herdr-status-tests--agent-status-calls 0
  "How often the stubbed `herdr-agent-status' was called.")

(defvar herdr-status-tests--read-calls 0
  "How often either stubbed read was called.")

(defvar herdr-status-tests--reads nil
  "Every terminal a run read the screen of, newest first.")

(defvar herdr-status-tests--screen-text
  (string-join
   '("⏺ The rebase landed clean."
     ""
     "✻ Worked for 12s"
     "※ recap: batch two is green; next is the completing-read layer."
     "──────────────────────────────────────────"
     "❯"
     "──────────────────────────────────────────"
     "  Opus 5 (1M context) | feat-x | 118366/200000 (59%)"
     "  -- INSERT -- ⏵⏵ auto mode on")
   "\n")
  "Screen text the stubbed read returns, chrome and all.")

(defun herdr-status-tests--entries ()
  "Return the agent entries the fake core reports."
  (list '((kind . "herdr") (server_key . "/tmp/hc.sock")
          (agent . "claude") (agent_status . "working")
          (agent_session . ((agent . "claude") (kind . "id")
                            (source . "herdr:claude") (value . "s1")))
          (name . "api-review") (terminal_title_stripped . "api-review")
          (terminal_id . "t1") (pane_id . "t1")
          (workspace_id . "herdr.el") (cwd . "/tmp/proj/"))
        '((kind . "herdr") (server_key . "/tmp/hc.sock")
          (agent . "codex") (agent_status . "idle")
          (agent_session . ((agent . "codex") (kind . "id")
                            (source . "herdr:codex") (value . "s2")))
          (name . "docs") (terminal_id . "t2") (pane_id . "t2")
          (workspace_id . "herdr.el") (cwd . "/tmp/proj/"))
        '((kind . "herdr") (server_key . "/tmp/hc.sock")
          (agent . "claude") (agent_status . "orbiting")
          (agent_session . ((agent . "claude") (kind . "id")
                            (source . "herdr:claude") (value . "s3")))
          (name . "beta-work") (terminal_id . "t3") (pane_id . "t3")
          (workspace_id . "other") (cwd . "/tmp/other/"))))

(defun herdr-status-tests--terminals ()
  "Return the terminal records the fake core reports."
  (list '((address . "t1") (status (app . "claude") (state . "working"))
          (labels (name . "api-review") (ws . "herdr.el")) (cwd . "/tmp/proj/"))
        '((address . "t2") (status (app . "codex") (state . "idle"))
          (labels (name . "docs") (ws . "herdr.el")) (cwd . "/tmp/proj/"))
        '((address . "t3") (status (app . "claude") (state . "orbiting"))
          (labels (name . "beta-work") (ws . "other")) (cwd . "/tmp/other/"))
        '((address . "t9") (labels (name . "shell") (ws . "herdr.el"))
          (cwd . "/tmp/proj/"))))

(defun herdr-status-tests--expand-section (section)
  "Expand SECTION and everything below it."
  (magit-section-show section)
  (dolist (child (copy-sequence (oref section children)))
    (herdr-status-tests--expand-section child)))

(defun herdr-status-tests--expand ()
  "Expand every section of the current dashboard buffer."
  (let ((inhibit-read-only t))
    (herdr-status-tests--expand-section magit-root-section)))

(defmacro herdr-status-tests--with-dashboard (&rest body)
  "Render a dashboard over the fake core and run BODY inside it."
  (declare (indent 0) (debug (body)))
  `(let ((herdr--recent-session-targets nil)
         (herdr-status-tests--agent-status-calls 0)
         (herdr-status-tests--read-calls 0)
         (herdr-status-tests--reads nil)
         (buffer (generate-new-buffer " *herdr-status-test*")))
     (unwind-protect
         (cl-letf (((symbol-function 'herdr-server-key)
                    (lambda () "/tmp/hc.sock"))
                   ((symbol-function 'herdr-available-p) (lambda () t))
                   ((symbol-function 'herdr-sessions)
                    #'herdr-status-tests--entries)
                   ((symbol-function 'herdr-terminals)
                    #'herdr-status-tests--terminals)
                   ((symbol-function 'herdr--entry-buffer) (lambda (_) nil))
                   ((symbol-function 'herdr-agent-status)
                    (lambda (_target)
                      (cl-incf herdr-status-tests--agent-status-calls)
                      '((provider . "limen") (availability . "connected"))))
                   ((symbol-function 'herdr-api-terminal-read)
                    (lambda (terminal &rest _)
                      (cl-incf herdr-status-tests--read-calls)
                      (push terminal herdr-status-tests--reads)
                      `((text . ,herdr-status-tests--screen-text)))))
           (with-current-buffer buffer
             (herdr-status-mode)
             (herdr-status-refresh)
             ,@body))
       (kill-buffer buffer))))

(defun herdr-status-tests--visible-text ()
  "Return only the dashboard text no section hides."
  (let ((pos (point-min))
        (parts nil))
    (while (< pos (point-max))
      (let ((next (next-single-char-property-change pos 'invisible)))
        (unless (get-char-property pos 'invisible)
          (push (buffer-substring-no-properties pos (min next (point-max)))
                parts))
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun herdr-status-tests--tail (heading)
  "Return the dashboard text from HEADING to the end of the buffer."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search nil)) (search-forward heading))
    (buffer-substring-no-properties (line-beginning-position) (point-max))))

(defun herdr-status-tests--section-text (heading)
  "Return the dashboard text from HEADING up to the next blank line."
  (save-excursion
    (goto-char (point-min))
    (let ((case-fold-search nil)) (search-forward heading))
    (buffer-substring-no-properties
     (line-beginning-position)
     (or (save-excursion (re-search-forward "^\n" nil t)) (point-max)))))

(ert-deftest herdr-status-is-an-interactive-command ()
  (should (commandp 'herdr-status))
  (should (commandp 'herdr-project-status))
  (should (commandp 'herdr-workspace-status))
  (should (commandp 'herdr-status-toggle-project))
  (should (commandp 'herdr-status-refresh))
  (should (commandp 'herdr-status-filter)))

(ert-deftest herdr-status-renders-agent-state-ahead-of-the-name ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should (re-search-forward "^ +● api-review +✳ claude +▣ t1" nil t))))

(ert-deftest herdr-status-click-on-a-row-visits-it ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (let ((row (re-search-forward "api-review" nil t))
          visited)
      (should (eq (keymap-lookup herdr-status-mode-map "<follow-link>")
                  'mouse-face))
      (should (get-char-property (1- row) 'mouse-face))
      (should-not (get-char-property (point-min) 'mouse-face))
      (cl-letf (((symbol-function 'mouse-set-point)
                 (lambda (_event &rest _) (goto-char row)))
                ((symbol-function 'herdr-visit)
                 (lambda (entry) (setq visited entry))))
        (funcall (keymap-lookup herdr-status-mode-map "<mouse-2>") nil))
      (should (equal (alist-get 'terminal_id visited) "t1")))))

(ert-deftest herdr-status-marks-each-agent-with-its-vendor-glyph ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should (re-search-forward "✳ claude" nil t))
    (should (equal (get-text-property (match-beginning 0) 'font-lock-face)
                   'herdr-status-harness-claude))
    (goto-char (point-min))
    (should (re-search-forward "⌬ codex" nil t))
    (should (equal (get-text-property (match-beginning 0) 'font-lock-face)
                   'herdr-status-harness-codex))))

(ert-deftest herdr-status-cuts-a-field-to-its-column-and-keeps-the-whole ()
  (let ((herdr-status-column-widths '((branch . 10))))
    (let* ((entries (list '((agent . "claude") (terminal_id . "t1")
                            (cwd . "/repo"))))
           (long "feat/limen-agent-interface"))
      (cl-letf (((symbol-function 'herdr-directory-branch) (lambda (_) long)))
        (let* ((widths (herdr-status--widths entries))
               (cell (herdr-status--field-column 'branch
                                                 (herdr-status--branch (car entries))
                                                 (herdr-status-field-width widths 'branch))))
          (should (= (herdr-status-field-width widths 'branch) 10))
          (should (string-match-p "feat/lime" cell))
          (should-not (string-match-p "interface" cell))
          (should (equal (get-text-property (1- (length cell))
                                            'herdr-status-full cell)
                         long))))))
  (let ((herdr-status-column-widths nil))
    (should-not (herdr-status-column-width 'branch))
    (let ((cell (herdr-status--cut "feat/limen-agent-interface" 40)))
      (should (equal cell "feat/limen-agent-interface"))
      (should-not (get-text-property 0 'herdr-status-full cell)))))

(ert-deftest herdr-status-echoes-the-field-point-stands-in ()
  (let ((herdr-status-echo-cut-fields t)
        (cut (herdr-status--cut "feat/limen-agent-interface" 10))
        echoed)
    (with-temp-buffer
      (insert " " cut " ")
      (goto-char 3)
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest arguments)
                   (setq echoed (apply #'format format arguments)))))
        (herdr-status--echo-cut-field))
      (should (equal echoed "feat/limen-agent-interface"))
      (setq echoed nil)
      (goto-char (point-min))
      (cl-letf (((symbol-function 'message)
                 (lambda (format &rest arguments)
                   (setq echoed (apply #'format format arguments)))))
        (herdr-status--echo-cut-field))
      (should-not echoed))))

(defun herdr-status-tests--cost (entry)
  "Return what ENTRY reports it has cost, or nil."
  (alist-get 'cost (alist-get 'tokens entry)))

(ert-deftest herdr-status-draws-a-column-a-package-registered ()
  (let* ((entries (list '((agent . "claude") (terminal_id . "t1") (cwd . "/repo")
                          (tokens . ((cost . "$1.20"))))
                        '((agent . "codex") (terminal_id . "t2") (cwd . "/repo"))))
         (herdr-status-field-glyphs (cons '(cost "$") herdr-status-field-glyphs))
         (herdr-status-columns
          (append herdr-status-columns
                  '((cost :value herdr-status-tests--cost))))
         (herdr-status-global-columns
          (append herdr-status-global-columns '(cost)))
         (widths (herdr-status--widths entries))
         (cells (lambda (entry)
                  (string-join
                   (delq nil (herdr-status--trailing-columns
                              entry widths nil))
                   "  "))))
    (should (= (herdr-status-field-width widths 'cost) (string-width "$1.20")))
    (should (string-match-p "\\$1\\.20" (funcall cells (car entries))))
    (should-not (string-match-p "1\\.20" (funcall cells (cadr entries))))))

(ert-deftest herdr-status-leaves-out-a-hidden-column ()
  (let* ((entries (list '((agent . "claude") (terminal_id . "t1") (cwd . "/repo"))))
         (cells (lambda ()
                  (let ((widths (herdr-status--widths entries)))
                    (string-join
                     (delq nil (herdr-status--trailing-columns
                                (car entries) widths nil))
                     "  ")))))
    (let ((herdr-status-global-columns '(branch)))
      (should-not (string-match-p "t1" (funcall cells)))
      (should-not (herdr-status-field-width
                   (herdr-status--widths entries) 'terminal)))
    (let ((herdr-status-global-columns '(terminal branch)))
      (should (string-match-p "t1" (funcall cells))))))

(ert-deftest herdr-status-picks-the-columns-shown ()
  (let ((herdr-status-global-columns '(terminal))
        (herdr-status-workspace-columns '(terminal))
        (herdr-status-columns '((terminal) (model) (branch))))
    (cl-letf (((symbol-function 'customize-set-variable)
               (lambda (symbol value) (set symbol value)))
              ((symbol-function 'herdr-status--buffers) #'ignore))
      (herdr-status-pick-columns '(branch model))
      (should (equal herdr-status-global-columns '(model branch)))
      (should (equal herdr-status-workspace-columns '(terminal))))))

(ert-deftest herdr-status-shows-the-project-only-on-a-global-dashboard ()
  (let ((herdr-status-global-columns '(terminal project branch))
        (herdr-status-workspace-columns '(terminal branch))
        (herdr-status-columns '((terminal) (project) (branch))))
    (with-temp-buffer
      (should (equal (mapcar #'car (herdr-status--shown-columns))
                     '(terminal project branch)))
      (setq herdr-status--project-root "/work/app/")
      (should (equal (mapcar #'car (herdr-status--shown-columns))
                     '(terminal branch))))))

(defmacro herdr-status-tests--choosing (&rest body)
  "Run BODY with `herdr-status-choose' handing its arguments to `chose'."
  (declare (indent 0) (debug (body)))
  `(let (chose)
     (cl-letf (((symbol-function 'herdr-status-choose)
                (lambda (groups pending commit &rest options)
                  (setq chose (list :groups groups :pending pending
                                    :commit commit :options options)))))
       ,@body)))

(ert-deftest herdr-status-keys-each-choice-by-a-free-letter ()
  (should (equal (herdr-status--choice-keys '(pane path "pin" model mode))
                 '("p" "a" "i" "m" "o"))))

(ert-deftest herdr-status-holds-a-choice-until-it-is-applied ()
  (let* ((committed nil)
         (choices (herdr-status--choices-make
                   :groups `(("Fields" a b (c . ,(lambda (_ _) '("x" "y")))))
                   :pending (list (cons 'b t))
                   :commit (lambda (chosen) (setq committed chosen)))))
    (cl-letf (((symbol-function 'herdr-status--choices) (lambda () choices)))
      (herdr-status--choice-toggle 'a)
      (herdr-status--choice-toggle (cons 'c (lambda (_ _) '("x" "y"))))
      (herdr-status--choice-toggle 'b)
      (should-not committed)
      (should (string-match-p
               "^2 c x,y$"
               (substring-no-properties
                (herdr-status--choice-description
                 (cons 'c #'ignore) t))))
      (herdr-status-choice-apply)
      (should (equal committed '((a . t) (c "x" "y")))))))

(ert-deftest herdr-status-picks-the-columns-shown-from-the-menu ()
  (let ((herdr-status-global-columns '(terminal branch))
        (herdr-status-columns '((terminal) (model) (branch))))
    (cl-letf (((symbol-function 'customize-set-variable)
               (lambda (symbol value) (set symbol value)))
              ((symbol-function 'herdr-status--buffers) #'ignore))
      (herdr-status-tests--choosing
        (herdr-status-columns-menu)
        (should (equal (plist-get chose :pending) '((terminal . t) (branch . t))))
        (funcall (plist-get chose :commit) '((model . t)))
        (should (equal herdr-status-global-columns '(model)))))))

(ert-deftest herdr-status-orders-the-agents-by-several-columns ()
  (let ((herdr-status-sorts
         '(("first" . (lambda (entry) (alist-get 'first entry)))
           ("second" . (lambda (entry) (alist-get 'second entry)))))
        (entries '(((first . "b") (second . "1"))
                   ((first . "a") (second . "2"))
                   ((first . "a") (second . "1")))))
    (with-temp-buffer
      (setq-local herdr-status--sort '(("first" "second")))
      (should (equal (herdr-status--sorted entries)
                     '(((first . "a") (second . "1"))
                       ((first . "a") (second . "2"))
                       ((first . "b") (second . "1"))))))))

(ert-deftest herdr-status-sorts-by-the-columns-chosen-in-order ()
  (herdr-status-tests--with-dashboard
    (herdr-status-tests--choosing
      (herdr-status-sort)
      (should (plist-get (plist-get chose :options) :ordered))
      (funcall (plist-get chose :commit) '(("name" . t) (reverse . t))))
    (should (equal herdr-status--sort '(("name") . t)))
    (should (equal (mapcar #'herdr--entry-label (herdr-status-visible-agents))
                   '("docs" "beta-work" "api-review")))
    (should (string-match-p "· by name ↑"
                            (herdr-status-tests--section-text "Agents ")))))

(ert-deftest herdr-status-filters-a-field-by-the-values-read ()
  (herdr-status-tests--with-dashboard
    (herdr-status-tests--choosing
      (herdr-status-filter)
      (funcall (plist-get chose :commit) '(("state" "working" "idle"))))
    (should (equal herdr-status--field-filters '(("state" "working" "idle"))))
    (should (equal (sort (mapcar #'herdr-status--state (herdr-status-visible-agents))
                         #'string<)
                   '("idle" "working")))
    (should (string-match-p "state=working,idle"
                            (herdr-status-tests--section-text "Agents ")))
    (herdr-status-tests--choosing
      (herdr-status-filter)
      (should (equal (plist-get chose :pending) '(("state" "working" "idle")))))))

(ert-deftest herdr-status-measures-a-column-of-its-own-width-per-row ()
  (let* ((entries (list '((agent . "claude") (terminal_id . "t1") (cwd . "/repo"))))
         (widths (herdr-status--widths entries)))
    (should-not (herdr-status-field-width widths 'directory))
    (should (herdr-status-field-width widths 'branch))))

(ert-deftest herdr-status-marks-oh-my-pi-with-a-pi ()
  (let ((mark (herdr-status-harness-glyph "omp")))
    (should mark)
    (should (equal (get-text-property 0 'face mark) 'herdr-status-harness-omp))
    (should (member (substring mark 0 1) '("\U000F03FF" "\ue22c" "π"))))
  (let ((herdr-status-nerd-font nil))
    (should (string-prefix-p "π" (herdr-status-harness-glyph "omp")))))

(ert-deftest herdr-status-leaves-magit-its-own-visibility-indicators ()
  (let ((magit-section-visibility-indicators
         '((magit-fringe-bitmap> . magit-fringe-bitmapv) ("…" . t))))
    (with-temp-buffer
      (herdr-status-mode)
      (should (equal magit-section-visibility-indicators
                     '((magit-fringe-bitmap> . magit-fringe-bitmapv)
                       ("…" . t))))
      (should (= left-margin-width 0)))))

(ert-deftest herdr-status-takes-margin-arrows-when-asked-for-them ()
  (let ((herdr-status-visibility-indicators '((?▸ . ?▾) (?▸ . ?▾))))
    (with-temp-buffer
      (herdr-status-mode)
      (should (equal magit-section-visibility-indicators
                     herdr-status-visibility-indicators))
      (should (> left-margin-width 0)))))

(ert-deftest herdr-status-keeps-an-unmarked-harness-in-its-column ()
  (let ((herdr-status-harness-marks '(("claude" "✳" . herdr-status-harness-claude))))
    (should (equal (herdr-status--harness-column '((agent . "codex")) 6)
                   "  codex "))
    (should (equal (herdr-status--harness-column '((agent . "claude")) 6)
                   (concat (propertize "✳" 'font-lock-face
                                       'herdr-status-harness-claude)
                           " claude")))))

(ert-deftest herdr-status-rows-carry-the-terminal-and-directory ()
  (let ((herdr-status-workspace-columns (mapcar #'car herdr-status-columns))
        (herdr-status-global-columns (mapcar #'car herdr-status-columns)))
    (herdr-status-tests--with-dashboard
      (let ((agents (herdr-status-tests--section-text "Agents ")))
        (should (string-match-p "▣ t1" agents))
        (should (string-match-p "/tmp/proj/" agents))))))

(ert-deftest herdr-status-expanded-agents-show-terminal-and-adapter-fields ()
  (let ((herdr-status-show-details t))
   (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "terminal_id +t1" text))
      (should (string-match-p "workspace_id +herdr.el" text))
      (should (string-match-p "provider +limen" text))))))

(ert-deftest herdr-status-collapsed-sections-fold-their-blank-line ()
  (herdr-status-tests--with-dashboard
    (dolist (section (oref magit-root-section children))
      (magit-section-hide section))
    (should (equal (herdr-status-tests--visible-text)
                   "\nAgents 3  · 1 working\nTerminals 1\n"))))

(ert-deftest herdr-status-sections-functions-insert-before-recent ()
  (let ((herdr-status-sections-functions
         (list (lambda (agents widths)
                 (magit-insert-section (herdr-status-tests-extra)
                   (magit-insert-heading (format "Extra %d" (length agents)))
                   (magit-insert-section (herdr-status-agent (car agents))
                     (magit-insert-heading
                       (herdr-status-agent-row (car agents) widths))))))))
    (herdr-status-tests--with-dashboard
      (herdr--record-session-target '("/tmp/hc.sock" . "t1"))
      (herdr-status-refresh)
      (goto-char (point-min))
      (should (looking-at "\nExtra 3"))
      (forward-line 2)
      (should (looking-at " +. +api-review +. +claude"))
      (should (equal (herdr-status-target-at-point) '("/tmp/hc.sock" . "t1")))
      (should (re-search-forward "^Recent 1" nil t)))))

(ert-deftest herdr-status-request-refresh-schedules-one-idle-redraw ()
  (let ((herdr-status-auto-refresh t)
        (herdr-status--timer nil))
    (herdr-status-tests--with-dashboard
      (unwind-protect
          (progn
            (herdr-status-request-refresh)
            (should (timerp herdr-status--timer))
            (let ((timer herdr-status--timer))
              (herdr-status-request-refresh)
              (should (eq herdr-status--timer timer))))
        (when herdr-status--timer
          (cancel-timer herdr-status--timer)
          (setq herdr-status--timer nil))))))

(ert-deftest herdr-status-refresh-asks-the-core-once-per-method ()
  (let ((herdr--recent-session-targets nil)
        (herdr-session-functions '(herdr-agent-sessions))
        (requests nil)
        (answered nil)
        (buffer (generate-new-buffer " *herdr-status-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-request-async)
                   (lambda (method _params callback &optional _errback _timeout)
                     (push (cons method callback) requests)
                     t)))
          (with-current-buffer buffer
            (herdr-status-mode)
            (herdr-status-refresh)
            (while-let ((request (seq-find (lambda (request) (not (memq request answered)))
                                           requests)))
              (push request answered)
              (funcall (cdr request)
                       (pcase (car request)
                         ("terminal.list" '((terminals)))))))
          (let ((methods (mapcar #'car requests)))
            (should (member "terminal.list" methods))
            (should (equal methods (seq-uniq methods)))))
      (kill-buffer buffer))))

(ert-deftest herdr-status-event-refresh-waits-while-the-user-types ()
  (let ((herdr-status-auto-refresh t)
        (herdr-status--timer nil)
        (refreshes 0)
        (busy t))
    (herdr-status-tests--with-dashboard
      (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                ((symbol-function 'herdr-status--input-busy-p) (lambda () busy))
                ((symbol-function 'herdr-status--refresh-rounds)
                 (lambda (&optional _cached) (cl-incf refreshes))))
        (unwind-protect
            (progn
              (herdr-status--refresh-buffers)
              (should (= refreshes 0))
              (should (timerp herdr-status--timer))
              (cancel-timer herdr-status--timer)
              (setq busy nil)
              (herdr-status--refresh-buffers)
              (should (= refreshes 1))
              (should-not herdr-status--timer))
          (when herdr-status--timer
            (cancel-timer herdr-status--timer)
            (setq herdr-status--timer nil)))))))

(ert-deftest herdr-status-lifecycle-event-redraws-while-the-user-types ()
  (let ((herdr-status-auto-refresh t)
        (herdr-status--timer nil)
        (herdr-status--urgent nil)
        (refreshes 0))
    (herdr-status-tests--with-dashboard
      (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                ((symbol-function 'herdr-status--input-busy-p) (lambda () t))
                ((symbol-function 'herdr-status--refresh-rounds)
                 (lambda (&optional _cached) (cl-incf refreshes))))
        (unwind-protect
            (progn
              (herdr-status--on-agent-event "server" "title" nil)
              (let ((settling herdr-status--timer))
                (herdr-status--on-agent-event "server" "status" nil)
                (should-not (eq herdr-status--timer settling))
                (should-not (memq settling timer-idle-list)))
              (cancel-timer herdr-status--timer)
              (herdr-status--refresh-buffers)
              (should (= refreshes 1))
              (should-not herdr-status--timer)
              (herdr-status--on-agent-event "server" "title" nil)
              (cancel-timer herdr-status--timer)
              (herdr-status--refresh-buffers)
              (should (= refreshes 1))
              (should (timerp herdr-status--timer)))
          (when herdr-status--timer
            (cancel-timer herdr-status--timer)
            (setq herdr-status--timer nil)))))))

(ert-deftest herdr-status-counts-a-pause-between-keystrokes-as-typing ()
  (let ((herdr-status-input-settle 1.0)
        idle)
    (cl-letf (((symbol-function 'input-pending-p) #'ignore)
              ((symbol-function 'active-minibuffer-window) #'ignore)
              ((symbol-function 'current-idle-time) (lambda () idle)))
      (should (herdr-status--input-busy-p))
      (setq idle (seconds-to-time 0.4))
      (should (herdr-status--input-busy-p))
      (setq idle (seconds-to-time 1.2))
      (should-not (herdr-status--input-busy-p)))))

(ert-deftest herdr-status-event-refresh-waits-for-input-to-settle ()
  (let ((herdr-status-auto-refresh t)
        (herdr-status-refresh-delay 0.4)
        (herdr-status-input-settle 1.0)
        (herdr-status--timer nil))
    (herdr-status-tests--with-dashboard
      (unwind-protect
          (progn
            (herdr-status-request-refresh)
            (should (timerp herdr-status--timer))
            (should (timer--idle-delay herdr-status--timer))
            (should (= (float-time (timer--time herdr-status--timer)) 1.0)))
        (when herdr-status--timer
          (cancel-timer herdr-status--timer)
          (setq herdr-status--timer nil))))))

(ert-deftest herdr-status-refreshes-when-an-attachment-ends ()
  (should (memq #'herdr-status--on-event herdr-terminal-exit-functions)))

(ert-deftest herdr-status-event-refresh-while-idle-runs-without-a-keypress ()
  (let ((herdr-status-auto-refresh t)
        (herdr-status-refresh-delay 0.4)
        (herdr-status-input-settle 1.0)
        (herdr-status--timer nil))
    (herdr-status-tests--with-dashboard
      (cl-letf (((symbol-function 'current-idle-time)
                 (lambda () (seconds-to-time 600))))
        (unwind-protect
            (progn
              (herdr-status-request-refresh)
              (should (timerp herdr-status--timer))
              (should-not (timer--idle-delay herdr-status--timer))
              (should (< (float-time (time-subtract
                                      (timer--time herdr-status--timer) nil))
                         2)))
          (when herdr-status--timer
            (cancel-timer herdr-status--timer)
            (setq herdr-status--timer nil)))))))

(ert-deftest herdr-status-terminals-section-excludes-terminals-running-an-agent ()
  (herdr-status-tests--with-dashboard
    (let ((terminals (herdr-status-tests--tail "Terminals ")))
      (should (string-match-p "Terminals 1" terminals))
      (should (string-match-p "t9" terminals))
      (should-not (string-match-p "t1" terminals)))))

(ert-deftest herdr-status-workspace-buffers-keep-a-dashboard-each ()
  (let ((herdr-status-buffer-name "*herdr-status*")
        (herdr-current-workspace-label-function (lambda () "arvato")))
    (should (equal (herdr-status-default-buffer-name) "*herdr-status*"))
    (should (equal (herdr-status-workspace-buffer-name) "*herdr-status: arvato*"))
    (let ((herdr-current-workspace-label-function #'ignore))
      (should (equal (herdr-status-workspace-buffer-name) "*herdr-status*")))))

(ert-deftest herdr-status-close-terminal-closes-what-point-stands-for ()
  (herdr-status-tests--with-dashboard
    (let (closes detached)
      (cl-letf (((symbol-function 'herdr-agent-close-terminal)
                 (lambda (terminal) (push terminal closes)))
                ((symbol-function 'herdr-agent-resolve-session)
                 (lambda (&rest _) (user-error "none")))
                ((symbol-function 'herdr-agent-detach)
                 (lambda (session) (push session detached)))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (goto-char (point-min))
        (should (re-search-forward "^Terminals " nil t))
        (forward-line 1)
        (herdr-status-close-terminal)
        (should (equal closes '("t9")))
        (should-not detached)
        (goto-char (point-min))
        (should (re-search-forward "api-review" nil t))
        (herdr-status-close-terminal)
        (should (equal (car closes) "t1"))))))

(ert-deftest herdr-status-new-in-the-terminals-section-opens-a-terminal ()
  (herdr-status-tests--with-dashboard
    (let (opened)
      (cl-letf (((symbol-function 'herdr-api-terminal-run)
                 (lambda (&rest args) (push args opened)))
                ((symbol-function 'herdr-agent-start)
                 (lambda (&rest _) (ert-fail "started an agent among terminals")))
                ((symbol-function 'herdr-workspace-label) (lambda (_) "ws"))
                ((symbol-function 'herdr-status-request-refresh) #'ignore))
        (goto-char (point-min))
        (should (re-search-forward "^Terminals " nil t))
        (forward-line 1)
        (herdr-status-new)
        (should (= 1 (length opened)))
        (should-not (plist-member (car opened) :argv))
        (should (equal (plist-get (car opened) :cwd) "/tmp/proj/"))
        (should (eq (plist-get (car opened) :no-parent) t))
        (should (equal (plist-get (car opened) :labels) '((ws . "herdr.el"))))
        (goto-char (point-min))
        (should (re-search-forward "^Terminals " nil t))
        (herdr-status-new)
        (should (equal (plist-get (car opened) :labels) '((ws . "ws"))))))))

(ert-deftest herdr-status-detaching-a-terminal-lets-go-of-it ()
  (herdr-status-tests--with-dashboard
    (let (let-go)
      (cl-letf (((symbol-function 'herdr-agent-let-go)
                 (lambda (target) (push target let-go)))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (goto-char (point-min))
        (should (re-search-forward "^Terminals " nil t))
        (forward-line 1)
        (herdr-status-detach)
        (should (equal let-go '(("/tmp/hc.sock" . "t9"))))))))

(ert-deftest herdr-status-stopping-a-terminal-closes-it ()
  (herdr-status-tests--with-dashboard
    (let (closes)
      (cl-letf (((symbol-function 'herdr-agent-close-terminal)
                 (lambda (terminal) (push terminal closes)))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (&rest _) (ert-fail "stopped an agent on a terminal")))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (goto-char (point-min))
        (should (re-search-forward "^Terminals " nil t))
        (forward-line 1)
        (herdr-status-stop)
        (should (equal closes '("t9")))))))

(ert-deftest herdr-status-project-scope-takes-the-worktrees-along ()
  (let ((herdr-project-root-function #'identity))
    (cl-letf (((symbol-function 'herdr-repository-root)
               (lambda (directory)
                 (when (string-prefix-p "/repo/" (file-name-as-directory directory))
                   "/repo"))))
      (should (equal (herdr-status--project-root "/repo") "/repo"))
      (should (equal (herdr-status--project-root "/repo/.worktrees/side") "/repo"))
      (should (equal (herdr-status--project-root "/elsewhere") "/elsewhere"))
      (let* ((default-directory "/repo/")
             (predicate (herdr-status--project-predicate)))
        (should (funcall predicate '((cwd . "/repo"))))
        (should (funcall predicate '((cwd . "/repo/.worktrees/side"))))
        (should (funcall predicate
                         '((cwd . "/repo") (foreground_cwd . "/repo/.worktrees/x"))))
        (should-not (funcall predicate '((cwd . "/elsewhere"))))
        (should-not (funcall predicate '((terminal_id . "t1"))))))))

(ert-deftest herdr-status-rename-asks-for-a-terminal-by-its-own-word ()
  (herdr-status-tests--with-dashboard
    (let (prompts offers renamed labelled)
      (cl-letf (((symbol-function 'read-string)
                 (lambda (prompt &optional initial &rest _)
                   (push prompt prompts) (push initial offers) "chosen"))
                ((symbol-function 'herdr-agent-offered-name)
                 (lambda (_entry) "offered"))
                ((symbol-function 'herdr-agent-rename)
                 (lambda (target name) (push (list target name) renamed)))
                ((symbol-function 'herdr-api-terminal-label)
                 (lambda (labels terminal)
                   (push (list terminal (alist-get 'name labels)) labelled)))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (goto-char (point-min))
        (should (re-search-forward "api-review" nil t))
        (call-interactively #'herdr-status-rename)
        (should (equal prompts '("Agent name: ")))
        (should (equal offers '("api-review")))
        (should (equal (cadar renamed) "chosen"))
        (should-not labelled)
        (goto-char (point-min))
        (should (re-search-forward "▣ t9" nil t))
        (call-interactively #'herdr-status-rename)
        (should (equal (car prompts) "Terminal name: "))
        (should (equal (car offers) "shell"))
        (should (equal (car labelled) '("t9" "chosen")))
        (should (= (length renamed) 1))))))

(ert-deftest herdr-status-rename-prefills-the-current-name-unless-told-not-to ()
  (let* ((entry '((agent . "claude") (name . "index-work") (terminal_id . "t9")
                 (server_key . "/tmp/hc.sock")))
        (terminal '((terminal_id . "t8") (name . "scratch")))
        (herdr-agent-title-function #'upcase)
        (at entry)
        offers)
    (cl-letf (((symbol-function 'herdr-status--attachable-at-point) (lambda () at))
              ((symbol-function 'read-string)
               (lambda (_prompt &optional initial &rest _) (push initial offers) "x"))
              ((symbol-function 'herdr-agent-rename) #'ignore)
              ((symbol-function 'herdr-api-terminal-label) #'ignore)
              ((symbol-function 'herdr-status-refresh) #'ignore))
      (call-interactively #'herdr-status-rename)
      (setq at terminal)
      (call-interactively #'herdr-status-rename)
      (let ((herdr-status-rename-prefill nil))
        (setq at entry)
        (call-interactively #'herdr-status-rename))
      (should (equal (reverse offers) '("INDEX-WORK" "scratch" nil))))))

(ert-deftest herdr-status-rename-offers-an-unnamed-agent-a-name ()
  (let ((entry '((agent . "claude") (terminal_id . "t9")
                 (server_key . "/tmp/hc.sock")))
        (herdr-agent-name-function (lambda (_entry) "derived"))
        offered)
    (cl-letf (((symbol-function 'herdr-status--attachable-at-point) (lambda () entry))
              ((symbol-function 'herdr-agent--occupied-names) (lambda (_) nil))
              ((symbol-function 'read-string)
               (lambda (_prompt &optional initial &rest _) (setq offered initial)))
              ((symbol-function 'herdr-agent-rename) #'ignore)
              ((symbol-function 'herdr-status-refresh) #'ignore))
      (call-interactively #'herdr-status-rename)
      (should (equal offered "derived")))))

(ert-deftest herdr-status-rename-afresh-offers-a-named-agent-a-new-name ()
  (let ((entry '((agent . "claude") (name . "index-work") (terminal_id . "t9")
                 (server_key . "/tmp/hc.sock")))
        (herdr-agent-name-function (lambda (_entry) "Index Work"))
        (herdr-agent-title-function #'upcase)
        offered renamed)
    (cl-letf (((symbol-function 'herdr-status--attachable-at-point) (lambda () entry))
              ((symbol-function 'herdr-agent--occupied-names) (lambda (_) '("index-work")))
              ((symbol-function 'read-string)
               (lambda (_prompt &optional initial &rest _) (setq offered initial) "Fresh One"))
              ((symbol-function 'herdr-agent-rename)
               (lambda (_target name) (setq renamed name)))
              ((symbol-function 'herdr-status-refresh) #'ignore))
      (call-interactively #'herdr-status-rename-afresh)
      (should (equal offered "INDEX-WORK"))
      (should (equal renamed "Fresh One"))
      (should (eq (lookup-key herdr-status-mode-map (kbd "M-R"))
                  #'herdr-status-rename-afresh)))))

(ert-deftest herdr-status-recent-section-follows-the-mru-order ()
  (herdr-status-tests--with-dashboard
    (setq herdr--recent-session-targets
          '(("/tmp/hc.sock" . "t3") ("/tmp/hc.sock" . "t1")))
    (herdr-status-refresh)
    (let ((recent (herdr-status-tests--section-text "Recent ")))
      (should (string-match-p "Recent 2" recent))
      (should (< (string-match "beta-work" recent)
                 (string-match "api-review" recent))))))

(ert-deftest herdr-status-draws-only-the-sections-asked-for ()
  (let ((herdr-status-sections '(terminals agents)))
    (herdr-status-tests--with-dashboard
      (setq herdr--recent-session-targets '(("/tmp/hc.sock" . "t1")))
      (herdr-status-refresh)
      (goto-char (point-min))
      (should-not (re-search-forward "^Recent" nil t))
      (should (< (progn (goto-char (point-min))
                        (re-search-forward "^Terminals" nil t))
                 (progn (goto-char (point-min))
                        (re-search-forward "^Agents" nil t)))))))

(ert-deftest herdr-status-draws-the-sections-of-its-scope ()
  (let ((herdr-status-sections '(recent agents))
        (herdr-status-workspace-sections '(agents)))
    (herdr-status-tests--with-dashboard
      (setq herdr--recent-session-targets '(("/tmp/hc.sock" . "t1")))
      (herdr-status-refresh)
      (goto-char (point-min))
      (should (re-search-forward "^Recent" nil t))
      (setq herdr-status--workspace "alpha")
      (herdr-status-refresh)
      (goto-char (point-min))
      (should-not (re-search-forward "^Recent" nil t)))))

(ert-deftest herdr-status-filters-compose-conjunctively ()
  (herdr-status-tests--with-dashboard
    (setq herdr-status--filters
          (list (cons 'agent-harness
                      (lambda (entry) (equal (alist-get 'agent entry) "claude")))
                (cons 'agent-state
                      (lambda (entry)
                        (equal (alist-get 'agent_status entry) "working")))))
    (herdr-status-refresh)
    (let ((agents (herdr-status-tests--section-text "Agents ")))
      (should (string-match-p "Agents 1/3" agents))
      (should (string-match-p "api-review" agents))
      (should-not (string-match-p "beta-work" agents))
      (should-not (string-match-p "docs" agents)))))

(ert-deftest herdr-status-registers-custom-predicates-by-name ()
  (herdr-status-tests--with-dashboard
    (let ((herdr-status-predicates
           (cons (cons 'only-codex
                       (lambda ()
                         (lambda (entry)
                           (equal (alist-get 'agent entry) "codex"))))
                 herdr-status-predicates)))
      (herdr-status-add-filter 'only-codex)
      (should (equal (mapcar #'car herdr-status--filters) '(only-codex)))
      (let ((agents (herdr-status-tests--section-text "Agents ")))
        (should (string-match-p "Agents 1/3" agents))
        (should (string-match-p "docs" agents))))))

(ert-deftest herdr-status-filters-survive-a-refresh ()
  (herdr-status-tests--with-dashboard
    (setq herdr-status--filters
          (list (cons 'attached (lambda (_entry) nil))))
    (herdr-status-refresh)
    (herdr-status-refresh)
    (should (equal (mapcar #'car herdr-status--filters) '(attached)))
    (should (string-match-p "Agents 0/3"
                            (herdr-status-tests--section-text "Agents ")))))

(ert-deftest herdr-status-clearing-filters-restores-every-agent ()
  (herdr-status-tests--with-dashboard
    (setq herdr-status--filters
          (list (cons 'attached (lambda (_entry) nil))))
    (herdr-status-refresh)
    (herdr-status-clear-filters)
    (should (null herdr-status--filters))
    (should (string-match-p "Agents 3"
                            (herdr-status-tests--section-text "Agents ")))))

(ert-deftest herdr-status-refresh-issues-no-per-agent-requests ()
  (herdr-status-tests--with-dashboard
    (should (= herdr-status-tests--agent-status-calls 0))))

(ert-deftest herdr-status-adapter-detail-is-fetched-once-per-refresh ()
  (let ((herdr-status-show-details t))
   (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (let ((expanded herdr-status-tests--agent-status-calls))
      (should (= expanded 3))
      (herdr-status-tests--expand)
      (should (= herdr-status-tests--agent-status-calls expanded))))))

(ert-deftest herdr-status-renders-an-unreachable-core-without-signalling ()
  (let ((herdr--recent-session-targets nil)
        (herdr-session-functions '(herdr-agent-sessions))
        (buffer (generate-new-buffer " *herdr-status-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-server-key) (lambda () "/tmp/gone.sock"))
                  ((symbol-function 'herdr--send-request)
                   (lambda (&rest _) (signal 'herdr-error (list "no herdr socket")))))
          (with-current-buffer buffer
            (herdr-status-mode)
            (herdr-status-refresh)
            (should (string-match-p "Agents 0  · core unreachable"
                                    (buffer-substring-no-properties
                                     (point-min) (point-max))))))
      (kill-buffer buffer))))

(ert-deftest herdr-status-state-face-falls-back-to-unknown ()
  (should (eq (herdr-status--state-face "working") 'herdr-status-state-working))
  (should (eq (herdr-status--state-face "orbiting")
              'herdr-status-state-unknown)))

(ert-deftest herdr-status-commands-reject-a-section-without-an-agent ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should-error (herdr-status--entry-at-point) :type 'user-error)
    (goto-char (point-min))
    (should (re-search-forward "^ +● " nil t))
    (should (equal (alist-get 'terminal_id (herdr-status--entry-at-point))
                   "t1"))))

(ert-deftest herdr-status-hands-the-transient-the-agent-at-point ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should-not (herdr-status-target-at-point))
    (should (re-search-forward "^ +● " nil t))
    (should (equal (herdr-status-target-at-point) '("/tmp/hc.sock" . "t1")))
    (should (equal (herdr-transient--target) '("/tmp/hc.sock" . "t1")))))

(ert-deftest herdr-status-opens-with-every-instance-collapsed ()
  (herdr-status-tests--with-dashboard
    (let ((text (herdr-status-tests--visible-text)))
      (should (string-match-p "Terminals 1" text))
      (should-not (string-match-p "shell" text))
      (should (string-match-p "● api-review" text))
      (should-not (string-match-p "terminal_id" text)))))

(defun herdr-status-tests--closed-agents ()
  "Return the names of the agent rows drawn closed, in the order drawn."
  (delq nil
        (mapcar (lambda (section)
                  (and (eq (oref section type) 'herdr-status-agent)
                       (oref section hidden)
                       (herdr--entry-label (oref section value))))
                (herdr-status--sections magit-root-section))))

(ert-deftest herdr-status-opens-the-rows-whose-state-asks-for-it ()
  (herdr-status-tests--with-dashboard
    (should (equal (herdr-status-tests--closed-agents) '("docs" "beta-work"))))
  (let ((herdr-status-expanded-states nil))
    (herdr-status-tests--with-dashboard
      (should (equal (herdr-status-tests--closed-agents)
                     '("api-review" "docs" "beta-work")))))
  (let ((herdr-status-expanded-states '("working" "idle")))
    (herdr-status-tests--with-dashboard
      (should (equal (herdr-status-tests--closed-agents) '("beta-work"))))))

(defun herdr-status-tests--group-headings ()
  "Return the label of every group section drawn, in the order drawn."
  (delq nil
        (mapcar (lambda (section)
                  (and (eq (oref section type) 'herdr-status-group)
                       (oref section value)))
                (herdr-status--sections magit-root-section))))

(ert-deftest herdr-status-draws-one-list-until-grouping-is-asked-for ()
  (let ((herdr-project-root-function #'herdr-status-tests--project-root))
    (herdr-status-tests--with-dashboard
      (should-not (herdr-status-tests--group-headings))
      (herdr-status-toggle-grouping)
      (should (equal (herdr-status-tests--group-headings) '("proj" "other")))
      (should (string-match-p "· in project"
                              (herdr-status-tests--section-text "Agents ")))
      (herdr-status-toggle-grouping)
      (should-not (herdr-status-tests--group-headings)))))

(defun herdr-status-tests--agent-sections ()
  "Return the agent rows drawn, in the order drawn."
  (seq-filter (lambda (section) (eq (oref section type) 'herdr-status-agent))
              (herdr-status--sections magit-root-section)))

(ert-deftest herdr-status-draws-every-agent-inside-its-group ()
  (herdr-status-tests--with-dashboard
    (herdr-status-group-by "harness")
    (should (equal (mapcar (lambda (section)
                             (herdr--entry-label (oref section value)))
                           (herdr-status-tests--agent-sections))
                   '("api-review" "beta-work" "docs")))
    (dolist (section (herdr-status-tests--agent-sections))
      (should (eq (oref (oref section parent) type) 'herdr-status-group)))))

(ert-deftest herdr-status-groups-an-agent-whose-directory-cannot-be-read ()
  "A terminal left in a directory Emacs may not open once emptied the list."
  (let ((herdr-project-root-function
         (lambda (&optional directory)
           (if (equal directory "/tmp/other/")
               (signal 'file-error (list "Opening directory"
                                         "Operation not permitted"
                                         directory))
             "/tmp/proj/"))))
    (should-error (funcall herdr-project-root-function "/tmp/other/")
                  :type 'file-error)
    (herdr-status-tests--with-dashboard
      (herdr-status-group-by "project")
      (should (equal (herdr-status-tests--group-headings) '("proj" "none")))
      (should (= 3 (length (herdr-status-tests--agent-sections)))))))

(ert-deftest herdr-status-groups-the-agents-by-the-unit-it-is-given ()
  (herdr-status-tests--with-dashboard
    (herdr-status-group-by "harness")
    (should (equal (herdr-status-tests--group-headings) '("claude" "codex")))
    (herdr-status-group-by "workspace")
    (should (equal (herdr-status-tests--group-headings) '("herdr.el" "other")))
    (herdr-status-group-by "state")
    (should (equal (herdr-status-tests--group-headings)
                   '("working" "idle" "orbiting")))
    (should-error (herdr-status-group-by "nonesuch") :type 'user-error)))

(ert-deftest herdr-status-keeps-a-group-collapsed-across-a-refresh ()
  (herdr-status-tests--with-dashboard
    (herdr-status-group-by "harness")
    (let ((section (seq-find (lambda (section)
                               (and (eq (oref section type) 'herdr-status-group)
                                    (equal (oref section value) "claude")))
                             (herdr-status--sections magit-root-section))))
      (magit-section-hide section))
    (herdr-status-refresh)
    (let ((section (seq-find (lambda (section)
                               (and (eq (oref section type) 'herdr-status-group)
                                    (equal (oref section value) "claude")))
                             (herdr-status--sections magit-root-section))))
      (should (oref section hidden)))))

(defun herdr-status-tests--section (type &optional label)
  "Return the first section of TYPE drawn, the agent row named LABEL for one."
  (seq-find (lambda (section)
              (and (eq (oref section type) type)
                   (or (null label)
                       (equal (herdr--entry-label (oref section value)) label))))
            (herdr-status--sections magit-root-section)))

(ert-deftest herdr-status-keeps-what-was-opened-or-closed-across-a-refresh ()
  "Herdr reports every agent anew on each fetch, revision and all."
  (herdr-status-tests--with-dashboard
    (let ((revision 0))
      (cl-letf* ((entries (symbol-function 'herdr-sessions))
                 ((symbol-function 'herdr-sessions)
                  (lambda ()
                    (cl-incf revision)
                    (mapcar (lambda (entry) (cons (cons 'revision revision) entry))
                            (funcall entries)))))
        (herdr-status-refresh)
        (magit-section-hide (herdr-status-tests--section 'herdr-status-agent "api-review"))
        (magit-section-show (herdr-status-tests--section 'herdr-status-agent "docs"))
        (herdr-status-refresh)
        (should (equal (herdr-status-tests--closed-agents) '("api-review" "beta-work")))
        (magit-section-hide (herdr-status-tests--section 'herdr-status-agents))
        (herdr-status-refresh)
        (should (oref (herdr-status-tests--section 'herdr-status-agents) hidden))))))

(ert-deftest herdr-status-toggles-the-rows-its-states-name ()
  (herdr-status-tests--with-dashboard
    (should (equal (herdr-status-tests--closed-agents) '("docs" "beta-work")))
    (herdr-status-toggle-expanded)
    (should (equal (herdr-status-tests--closed-agents)
                   '("api-review" "docs" "beta-work")))
    (herdr-status-toggle-expanded)
    (should (equal (herdr-status-tests--closed-agents) '("docs" "beta-work")))
    (let ((herdr-status-expanded-states nil))
      (herdr-status-toggle-expanded)
      (should-not (herdr-status-tests--closed-agents)))))

(ert-deftest herdr-status-expanding-an-instance-reveals-its-body ()
  (let ((herdr-status-show-details t))
   (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (let ((text (herdr-status-tests--visible-text)))
      (should (string-match-p "workspace_id +herdr.el" text))
      (should (string-match-p "terminal_id +t1" text))))))

(ert-deftest herdr-status-preview-shows-what-the-agent-last-said ()
  (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (let ((text (buffer-substring-no-properties (point-min) (point-max))))
      (should (string-match-p "^ ┃ ⏺ The rebase landed clean\\." text))
      (should (string-match-p "✻ Worked for 12s" text))
      (should (string-match-p "※ recap: batch two is green" text))
      (should-not (string-match-p "❯" text))
      (should-not (string-match-p "auto mode on" text))
      (should-not (string-match-p "118366/200000" text)))))

(ert-deftest herdr-status-orders-the-agents-by-the-column-asked-for ()
  (herdr-status-tests--with-dashboard
    (should (equal (mapcar #'herdr--entry-label (herdr-status-visible-agents))
                   '("api-review" "docs" "beta-work")))
    (herdr-status-sort-by "name")
    (should (equal (mapcar #'herdr--entry-label (herdr-status-visible-agents))
                   '("api-review" "beta-work" "docs")))
    (should (string-match-p "· by name ↓"
                            (herdr-status-tests--section-text "Agents ")))
    (herdr-status-sort-by "name")
    (should (equal (mapcar #'herdr--entry-label (herdr-status-visible-agents))
                   '("docs" "beta-work" "api-review")))
    (should (string-match-p "· by name ↑"
                            (herdr-status-tests--section-text "Agents ")))
    (herdr-status-sort-clear)
    (should (equal (mapcar #'herdr--entry-label (herdr-status-visible-agents))
                   '("api-review" "docs" "beta-work")))))

(ert-deftest herdr-status-sorts-working-agents-to-the-top-by-state ()
  (herdr-status-tests--with-dashboard
    (herdr-status-sort-by "state")
    (should (equal (mapcar #'herdr-status--state
                           (herdr-status-visible-agents))
                   '("working" "idle" "orbiting")))))

(ert-deftest herdr-status-orders-terminals-by-their-number-not-their-text ()
  (should (equal (sort (mapcar (lambda (terminal)
                                 (cons terminal
                                       (herdr-status--terminal-key
                                        `((terminal_id . ,terminal)))))
                               '("t10" "t1x" "t2" "t9" "t1w" "t1"))
                       (lambda (a b) (string-lessp (cdr a) (cdr b))))
                 '(("t1" . "t00000001") ("t1w" . "t00000001w") ("t1x" . "t00000001x")
                   ("t2" . "t00000002") ("t9" . "t00000009") ("t10" . "t00000010"))))
  (should (string-lessp (herdr-status--terminal-key '((terminal_id . "box/t9")))
                        (herdr-status--terminal-key '((terminal_id . "box/t10"))))))

(ert-deftest herdr-status-sort-commands-refuse-outside-the-dashboard ()
  (with-temp-buffer
    (should-error (herdr-status-sort-by "name") :type 'user-error))
  (herdr-status-tests--with-dashboard
    (should-error (herdr-status-sort-reverse) :type 'user-error)))

(ert-deftest herdr-status-toggles-the-details-of-one-dashboard ()
  (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (should-not (string-match-p "terminal_id +t1" (buffer-string)))
    (herdr-status-toggle-details)
    (herdr-status-tests--expand)
    (should herdr-status-show-details)
    (should (local-variable-p 'herdr-status-show-details))
    (should (string-match-p "terminal_id +t1" (buffer-string)))
    (herdr-status-toggle-details)
    (should-not (string-match-p "terminal_id +t1" (buffer-string)))))

(ert-deftest herdr-status-refuses-to-toggle-details-elsewhere ()
  (with-temp-buffer
    (should-error (herdr-status-toggle-details) :type 'user-error)))

(ert-deftest herdr-status-preview-drops-tool-calls-and-their-output ()
  (should (equal (herdr-status--preview-lines
                  (string-join
                   '("⏺ Read(herdr-status.el)"
                     "  ⎿  Read 240 lines"
                     "⏺ Bash(git status)"
                     "  ⎿  nothing to commit"
                     "• Ran cargo test"
                     "  └ 41 passed"
                     "⏺ The suite is green; nothing left to fix.")
                   "\n"))
                 '("⏺ The suite is green; nothing left to fix."))))

(ert-deftest herdr-status-counts-the-agents-someone-is-waiting-on ()
  (cl-letf (((symbol-function 'herdr-status-tests--entries)
             (let ((entries (herdr-status-tests--entries)))
               (lambda ()
                 (cons (cons '(agent_status . "blocked")
                             (assq-delete-all 'agent_status
                                              (copy-alist (car entries))))
                       (cdr entries))))))
    (herdr-status-tests--with-dashboard
      (goto-char (point-min))
      (should (re-search-forward "Agents 3 .*· 1 blocked" nil t)))))

(ert-deftest herdr-status-airs-the-preview-and-folds-the-air-away ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should (re-search-forward "^ +● api-review" nil t))
    (forward-line 1)
    (should (equal (get-text-property (line-end-position) 'line-height)
                   (list (+ (default-line-height) herdr-status-preview-spacing)
                         0)))
    (should-not (invisible-p (line-end-position)))
    (magit-section-hide (magit-section-at (line-beginning-position 0)))
    (should (invisible-p (line-end-position)))))

(ert-deftest herdr-status-quiets-only-the-lines-the-harness-wrote ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should (re-search-forward "✻ Worked for 12s" nil t))
    (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                'herdr-status-preview-status))
    (goto-char (point-min))
    (should (re-search-forward "The rebase landed clean" nil t))
    (should-not (eq (get-text-property (match-beginning 0) 'font-lock-face)
                    'herdr-status-preview-status))))

(ert-deftest herdr-status-leaves-window-margins-alone-without-arrows ()
  (let ((set nil))
    (cl-letf (((symbol-function 'set-window-margins)
               (lambda (&rest arguments) (push arguments set))))
      (with-temp-buffer
        (herdr-status-mode)
        (set-window-buffer (selected-window) (current-buffer))
        (herdr-status--widen-fringe)
        (should-not set)))))

(ert-deftest herdr-status-refuses-to-redraw-from-inside-its-own-requests ()
  (herdr-status-tests--with-dashboard
    (let ((depth 0)
          (deepest 0))
      (cl-letf* ((entries (symbol-function 'herdr-sessions))
                 ((symbol-function 'herdr-sessions)
                  (lambda (&rest arguments)
                    (cl-incf depth)
                    (setq deepest (max deepest depth))
                    (when (< depth 3)
                      (herdr-status--refresh-buffers))
                    (prog1 (apply entries arguments)
                      (cl-decf depth)))))
        (herdr-status-refresh)
        (should (= deepest 1))))))

(ert-deftest herdr-status-heads-the-agents-section-like-every-other ()
  (herdr-status-tests--with-dashboard
    (dolist (heading '("Agents " "Terminals "))
      (goto-char (point-min))
      (let ((case-fold-search nil))
        (should (search-forward heading nil t)))
      (should (eq (get-text-property (line-beginning-position) 'font-lock-face)
                  'magit-section-heading)))))

(ert-deftest herdr-status-reads-every-preview-through-terminal-read ()
  (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (should (member "t9" herdr-status-tests--reads))
    (should (member "t1" herdr-status-tests--reads))))

(ert-deftest herdr-status-leaves-a-plain-terminal-out-of-the-markdown-renderer ()
  (let ((rendered 0))
    (cl-letf (((symbol-function 'memex-markdown-render)
               (lambda (markdown &optional _code)
                 (cl-incf rendered)
                 markdown)))
      (herdr-status-tests--with-dashboard
        (herdr-status-tests--expand)
        (should (= rendered 3))))))

(ert-deftest herdr-status-previews-a-terminal-without-the-agent-rule ()
  (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (let ((terminals (herdr-status-tests--tail "Terminals ")))
      (should (string-match-p "^ +shell .*▣ t9\\_>" terminals))
      (should (string-match-p "^   ⏺ The rebase landed clean\\." terminals))
      (should-not (string-match-p "┃" terminals))
      (should-not (string-match-p "workspace_id" terminals)))))

(ert-deftest herdr-status-shows-terminal-metadata-once-details-are-on ()
  (let ((herdr-status-show-details t))
    (herdr-status-tests--with-dashboard
      (herdr-status-tests--expand)
      (let ((terminals (herdr-status-tests--tail "Terminals ")))
        (should (string-match-p "workspace_id +herdr.el" terminals))
        (should-not (string-match-p "server_key" terminals))))))

(ert-deftest herdr-status-preview-keeps-the-blank-between-paragraphs ()
  (should (equal (herdr-status--preview-lines
                  (string-join '("" "" "first paragraph" "" ""
                                 "⏺ Read(x.el)" "" "second paragraph" "")
                               "\n"))
                 '("first paragraph" "" "second paragraph"))))

(ert-deftest herdr-status-preview-draws-markdown-where-a-renderer-exists ()
  (let ((herdr-status-preview-markdown t))
    (cl-letf (((symbol-function 'memex-markdown-render)
               (lambda (markdown &optional _code)
                 (replace-regexp-in-string "\\*\\*" "" markdown))))
      (should (equal (herdr-status--render-preview '("**bold** words"))
                     '("bold words"))))
    (cl-letf (((symbol-function 'memex-markdown-render)
               (lambda (&rest _) (error "no renderer here"))))
      (should (equal (herdr-status--render-preview '("**bold** words"))
                     '("**bold** words")))))
  (let ((herdr-status-preview-markdown nil))
    (cl-letf (((symbol-function 'memex-markdown-render)
               (lambda (&rest _) "rendered")))
      (should (equal (herdr-status--render-preview '("**bold** words"))
                     '("**bold** words"))))))

(ert-deftest herdr-status-preview-keeps-only-what-was-said ()
  (should (equal
           (herdr-status--preview-lines
            (string-join
             '("› is henia installed globally?"
               "• I’ll check whether henia is on your PATH and where it points."
               "│ whence -a henia"
               "• No—henia isn’t on your PATH.  There is a local build."
               "─ Conversation recap ──────────────────────────────────────────"
               "Henia builds and lints local artifacts; Phora deploys."
               "gpt-6-astra high · ~/projects/henia")
             "\n"))
           '("› is henia installed globally?"
             "• I’ll check whether henia is on your PATH and where it points."
             "• No—henia isn’t on your PATH.  There is a local build."
             "Henia builds and lints local artifacts; Phora deploys."))))

(ert-deftest herdr-status-preview-is-fetched-once-per-refresh ()
  (herdr-status-tests--with-dashboard
    (should (= herdr-status-tests--read-calls 1))
    (herdr-status-tests--expand)
    (should (= herdr-status-tests--read-calls 4))
    (herdr-status-tests--expand)
    (should (= herdr-status-tests--read-calls 4))))

(ert-deftest herdr-status-preview-can-be-turned-off ()
  (let ((herdr-status-preview-lines 0))
    (herdr-status-tests--with-dashboard
      (herdr-status-tests--expand)
      (should (= herdr-status-tests--read-calls 0))
      (should-not (string-match-p
                   "The rebase landed clean"
                   (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest herdr-status-shows-the-name-the-harness-assigned ()
  (let ((herdr-status-show-details t))
   (herdr-status-tests--with-dashboard
    (herdr-status-tests--expand)
    (should (string-match-p "terminal_title_stripped +api-review"
                            (buffer-substring-no-properties
                             (point-min) (point-max)))))))

(ert-deftest herdr-status-claims-the-selected-window ()
  (let ((herdr-status-buffer-name " *herdr-status-display-test*")
        (display-buffer-alist
         '((".*" (display-buffer-in-side-window) (side . right)))))
    (cl-letf (((symbol-function 'herdr-status-refresh) #'ignore))
      (unwind-protect
          (save-window-excursion
            (let ((origin (selected-window)))
              (herdr-status)
              (should (eq (selected-window) origin))
              (should (equal (buffer-name (window-buffer origin))
                             herdr-status-buffer-name))))
        (when-let* ((buffer (get-buffer herdr-status-buffer-name)))
          (kill-buffer buffer))))))

(defun herdr-status-tests--indicator-at-point ()
  "Return the visibility indicator overlay on the current line, if any."
  (cl-some (lambda (overlay) (overlay-get overlay 'magit-vis-indicator))
           (overlays-in (line-beginning-position) (line-end-position))))

(ert-deftest herdr-status-draws-collapse-indicators-on-the-first-render ()
  (let ((magit-section-visibility-indicators
         '((magit-fringe-bitmap> . magit-fringe-bitmapv) ("…" . t))))
    (herdr-status-tests--with-dashboard
      (herdr-status-refresh)
      (goto-char (point-min))
      (should (search-forward "Terminals 1" nil t))
      (should (herdr-status-tests--indicator-at-point))
      (goto-char (point-min))
      (should (re-search-forward "^ +○ docs" nil t))
      (should (herdr-status-tests--indicator-at-point)))))

(ert-deftest herdr-status-keeps-its-own-fringe-width ()
  (with-temp-buffer
    (herdr-status-mode)
    (should (memq #'herdr-status--widen-fringe
                  (buffer-local-value 'window-configuration-change-hook
                                      (current-buffer))))))

(ert-deftest herdr-status-marks-the-entries-emacs-has-a-buffer-for ()
  (herdr-status-tests--with-dashboard
    (cl-letf (((symbol-function 'herdr--entry-buffer)
               (lambda (entry)
                 (when (member (alist-get 'terminal_id entry) '("t1" "t9"))
                   (current-buffer)))))
      (herdr-status-refresh))
    (goto-char (point-min))
    (should (re-search-forward
             (concat "^" (regexp-quote herdr-status-attached-glyph)
                     " ● api-review")
             nil t))
    (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                'herdr-status-attached))
    (should (eq (get-text-property (- (point) 2) 'font-lock-face)
                'herdr-status-label))
    (goto-char (point-min))
    (should (re-search-forward "^ +○ docs" nil t))
    (should (eq (get-text-property (- (point) 2) 'font-lock-face)
                'herdr-status-label-quiet))
    (goto-char (point-min))
    (should (re-search-forward
             (concat "^" (regexp-quote herdr-status-attached-glyph) " +shell")
             nil t))))

(ert-deftest herdr-status-lights-the-foreground-agent-a-window-shows ()
  (herdr-status-tests--with-dashboard
    (let ((buffers (list (cons "t1" (generate-new-buffer " *api-review*"))
                         (cons "t2" (generate-new-buffer " *docs*"))))
          (label (lambda (name)
                   (goto-char (point-min))
                   (re-search-forward (concat " " name))
                   (get-text-property (- (point) 2) 'font-lock-face)))
          (target (lambda (name)
                    (herdr--entry-target
                     (cl-find name (herdr-status-cached-agents)
                              :key #'herdr--entry-label :test #'equal)))))
      (unwind-protect
          (save-window-excursion
            (delete-other-windows)
            (cl-letf (((symbol-function 'herdr--entry-buffer)
                       (lambda (entry)
                         (cdr (assoc (alist-get 'terminal_id entry) buffers))))
                      ((symbol-function 'herdr-agent-buffer-target)
                       (lambda (buffer)
                         (when-let* ((terminal (car (rassq buffer buffers))))
                           (herdr--entry-target
                            (cl-find terminal (herdr-status-cached-agents)
                                     :key (lambda (entry) (alist-get 'terminal_id entry))
                                     :test #'equal))))))
              (herdr--record-session-target (funcall target "api-review"))
              (should (eq (funcall label "api-review") 'herdr-status-label))
              (set-window-buffer (selected-window) (cdr (assoc "t1" buffers)))
              (set-window-buffer (split-window) (cdr (assoc "t2" buffers)))
              (herdr-status--recolour-labels)
              (should (eq (funcall label "api-review") 'herdr-status-label-foreground))
              (should (eq (funcall label "docs") 'herdr-status-label))
              (herdr--record-session-target (funcall target "docs"))
              (should (eq (funcall label "docs") 'herdr-status-label-foreground))
              (should (eq (funcall label "api-review") 'herdr-status-label))
              (funcall label "docs")
              (should (memq 'herdr-status-foreground-row
                            (mapcar (lambda (o) (overlay-get o 'face))
                                    (overlays-at (line-beginning-position)))))
              (funcall label "api-review")
              (should-not (memq 'herdr-status-foreground-row
                                (mapcar (lambda (o) (overlay-get o 'face))
                                        (overlays-at (line-beginning-position)))))
              (let ((herdr-status-shade-foreground-row nil))
                (herdr-status--recolour-labels)
                (should-not (seq-some (lambda (o)
                                        (eq (overlay-get o 'face)
                                            'herdr-status-foreground-row))
                                      (overlays-in (point-min) (point-max)))))
              (let ((agents (herdr-status-cached-agents)))
                (dolist (case '(("docs" . herdr-status-label-foreground)
                                ("api-review" . herdr-status-label)))
                  (let ((name (herdr-status-label
                               (cl-find (car case) agents
                                        :key #'herdr--entry-label :test #'equal)
                               agents)))
                    (should (equal name (car case)))
                    (should (eq (get-text-property 0 'face name) (cdr case))))))))
        (mapc (lambda (pair) (kill-buffer (cdr pair))) buffers)))))

(ert-deftest herdr-status-drops-the-marker-column-when-the-glyph-is-nil ()
  (let ((herdr-status-attached-glyph nil))
    (herdr-status-tests--with-dashboard
      (cl-letf (((symbol-function 'herdr--entry-buffer)
                 (lambda (entry)
                   (when (equal (alist-get 'terminal_id entry) "t1")
                     (current-buffer)))))
        (herdr-status-refresh))
      (goto-char (point-min))
      (should (re-search-forward "^● api-review" nil t))
      (should (eq (get-text-property (- (point) 2) 'font-lock-face)
                  'herdr-status-label))
      (goto-char (point-min))
      (should (re-search-forward "^○ docs" nil t))
      (should (eq (get-text-property (- (point) 2) 'font-lock-face)
                  'herdr-status-label-quiet)))))

(ert-deftest herdr-status-rows-show-the-terminal-each-agent-runs-in ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should (re-search-forward "^ +● api-review +✳ claude +▣ t1 +/ /tmp/proj/$" nil t))
    (goto-char (point-min))
    (should (re-search-forward "^ +● beta-work +✳ claude +▣ t3 +/ /tmp/other/$" nil t))))

(ert-deftest herdr-status-visits-the-terminal-at-point ()
  (herdr-status-tests--with-dashboard
    (let ((visited nil))
      (cl-letf (((symbol-function 'herdr-visit)
                 (lambda (entry) (setq visited entry))))
        (goto-char (point-min))
        (should (re-search-forward "^ +shell" nil t))
        (herdr-status-visit)
        (should (equal (alist-get 'terminal_id visited) "t9"))
        (should (equal (alist-get 'server_key visited) "/tmp/hc.sock"))))))

(ert-deftest herdr-status-switch-reads-the-agents-the-dashboard-shows ()
  (herdr-status-tests--with-dashboard
    (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                   '("api-review" "docs" "beta-work")))
    (setq herdr-status--filters
          (list (cons 'agent-harness
                      (lambda (entry) (equal (alist-get 'agent entry) "codex")))))
    (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                   '("docs")))
    (with-temp-buffer
      (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                     '("api-review" "docs" "beta-work"))))))

(ert-deftest herdr-status-switch-reads-the-section-point-is-in ()
  (herdr-status-tests--with-dashboard
    (herdr--record-session-target '("/tmp/hc.sock" . "t1"))
    (herdr--record-session-target '("/tmp/hc.sock" . "t3"))
    (herdr-status-refresh)
    (goto-char (point-min))
    (should (re-search-forward "^Recent 2" nil t))
    (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                   '("beta-work" "api-review")))
    (goto-char (point-min))
    (should (re-search-forward "^Agents 3" nil t))
    (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                   '("api-review" "docs" "beta-work")))
    (setq herdr-status--filters
          (list (cons 'agent-harness
                      (lambda (entry) (equal (alist-get 'agent entry) "codex")))))
    (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                   '("docs")))))

(ert-deftest herdr-status-cuts-a-name-too-long-for-the-column ()
  (let ((herdr-status-name-width 12))
    (herdr-status-tests--with-dashboard
      (cl-letf (((symbol-function 'herdr-status-tests--entries)
                 (lambda ()
                   (list '((kind . "herdr") (server_key . "/tmp/hc.sock")
                           (agent . "claude") (agent_status . "working")
                           (name . "close the gap to mmap, maybe advise him")
                           (terminal_id . "t1") (pane_id . "t1")
                           (workspace_id . "herdr.el") (cwd . "/tmp/proj/"))))))
        (herdr-status-refresh))
      (let ((agents (herdr-status-tests--section-text "Agents ")))
        (should (string-match-p "close the g…" agents))
        (should-not (string-match-p "maybe advise him" agents))
        (should (string-match-p "✳ claude" agents))))))

(ert-deftest herdr-read-agent-draws-rows-without-the-dashboard-noise ()
  (herdr-status-tests--with-dashboard
    (let* ((entries (herdr-status-switch-agents))
           (affix (herdr-status--read-agent-affixation entries))
           (entry (cl-find "api-review" entries
                           :key #'herdr--entry-label :test #'equal))
           (parts (funcall affix "api-review" entry))
           (shown (nth 0 parts))
           (prefix (nth 1 parts))
           (suffix (nth 2 parts)))
      (should (equal shown "api-review"))
      (let ((glyph (herdr-status-glyph herdr-status-state-glyph)))
        (should (equal (string-trim prefix) glyph))
        (should (eq (get-text-property (string-match (regexp-quote glyph) prefix)
                                       'face prefix)
                    'herdr-status-state-working)))
      (should (string-match-p "✳ claude" suffix))
      (should (string-prefix-p "  " suffix))
      (should (string-match-p "proj" suffix))
      (should (string-match-p "t1  " suffix))
      (should-not (string-match-p "▣" suffix))
      (should-not (string-match-p "▤" suffix))
      (should-not (string-match-p "/tmp/proj/" suffix))
      (should (text-property-not-all 0 (length suffix) 'face nil suffix)))))

(ert-deftest herdr-read-agent-cuts-a-long-name-for-the-row-alone ()
  (herdr-status-tests--with-dashboard
    (let* ((long (make-string 200 ?x))
           (entries (list `((name . ,long) (agent . "claude")
                            (agent_status . "idle") (terminal_id . "t9")
                            (server_key . "/tmp/hc.sock") (cwd . "/tmp/proj/"))))
           (herdr-read-agent-name-width 20)
           (parts (funcall (herdr-status--read-agent-affixation entries)
                           long (car entries))))
      (should (= (string-width (nth 0 parts)) 20))
      (should (string-suffix-p "…" (nth 0 parts)))
      (should (string-prefix-p "  " (nth 2 parts))))))

(ert-deftest herdr-read-entry-draws-an-affixation-when-given-one ()
  (herdr-status-tests--with-dashboard
    (let ((entries (herdr-status-switch-agents))
          metadata)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (setq metadata (cdr (funcall table "" nil 'metadata)))
                   "api-review")))
        (herdr-read-entry "Switch: " entries
                          :affixation (lambda (candidate _entry)
                                        (list (substring candidate 0 3) "<" ">"))
                          :group nil))
      (should (alist-get 'affixation-function metadata))
      (should-not (alist-get 'annotation-function metadata))
      (should-not (alist-get 'group-function metadata))
      (should (equal (funcall (alist-get 'affixation-function metadata)
                              '("api-review"))
                     '(("api" "<" ">"))))
      (should (equal (funcall (alist-get 'affixation-function metadata)
                              '("nothing here"))
                     '(("nothing here" "" "")))))))

(ert-deftest herdr-read-agent-puts-local-agents-under-a-workspace-heading ()
  (herdr-status-tests--with-dashboard
    (let* ((entries (herdr-status-switch-agents))
           (docs (cl-find "docs" entries :key #'herdr--entry-label :test #'equal))
           table)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt collection &rest _)
                   (setq table collection)
                   "docs")))
        (should (eq (herdr-read-agent "Message: " entries (list docs)) docs)))
      (let ((group (alist-get 'group-function (cdr (funcall table "" nil 'metadata))))
            (candidates (funcall table "" nil t)))
        (should (equal (car candidates) "docs"))
        (should (equal (funcall group "docs" nil) "Workspace"))
        (should (equal (funcall group "api-review" nil) "Global"))))))

(ert-deftest herdr-status-switch-visits-the-agent-that-was-read ()
  (herdr-status-tests--with-dashboard
    (let (visited switched)
      (cl-letf (((symbol-function 'herdr-visit)
                 (lambda (entry) (setq visited entry) nil))
                ((symbol-function 'herdr-agent-switch)
                 (lambda (target) (setq switched target) nil)))
        (let ((entry (cl-find "docs" (herdr-status-switch-agents)
                              :key #'herdr--entry-label :test #'equal)))
          (herdr-status-switch entry)
          (should (equal (alist-get 'terminal_id visited) "t2"))
          (should-not switched)
          (herdr-status-switch entry t)
          (should (equal switched (herdr--entry-target entry))))))))

(ert-deftest herdr-status-target-is-nil-outside-the-dashboard ()
  (with-temp-buffer
    (should-not (herdr-status-target-at-point))))

(ert-deftest herdr-status-hands-out-the-entry-at-point ()
  (herdr-status-tests--with-dashboard
    (goto-char (point-min))
    (should-not (herdr-status-entry-at-point))
    (should (re-search-forward "^ +● " nil t))
    (should (equal (alist-get 'cwd (herdr-status-entry-at-point))
                   "/tmp/proj/"))
    (goto-char (point-min))
    (should (re-search-forward "^ +shell" nil t))
    (should (equal (alist-get 'terminal_id (herdr-status-entry-at-point)) "t9"))))

(ert-deftest herdr-status-rows-show-where-the-agent-is-running ()
  (herdr-status-tests--with-dashboard
    (cl-letf (((symbol-function 'herdr-status-tests--entries)
               (lambda ()
                 (list '((kind . "herdr") (server_key . "/tmp/hc.sock")
                         (agent . "claude") (agent_status . "working")
                         (name . "api-review") (terminal_id . "t1")
                         (pane_id . "t1") (workspace_id . "herdr.el")
                         (cwd . "/tmp/proj/")
                         (foreground_cwd . "/tmp/proj/.worktrees/feat-x"))))))
      (herdr-status-refresh))
    (let ((agents (herdr-status-tests--section-text "Agents ")))
      (should (string-match-p "/tmp/proj/\\.worktrees/feat-x" agents)))))

(ert-deftest herdr-status-entry-is-nil-outside-the-dashboard ()
  (with-temp-buffer
    (should-not (herdr-status-entry-at-point))))

;;;; Dispatch

(defun herdr-status-tests--suffix-command (prefix key)
  "Return the command PREFIX runs for KEY, or nil when it binds none.
Transient answers with either (CLASS . PLIST) or (LEVEL CLASS PLIST)
depending on its version."
  (when-let* ((suffix (ignore-errors (transient-get-suffix prefix key))))
    (or (plist-get (cdr suffix) :command)
        (and (> (length suffix) 2) (plist-get (nth 2 suffix) :command)))))

(ert-deftest herdr-status-dispatch-mirrors-the-keymap ()
  (dolist (key '("RET" "o" "R" "d" "x" "n" "N" "f" "O" "i" "h" "g" "p" "Z" "q"))
    (let ((bound (keymap-lookup herdr-status-mode-map key))
          (offered (herdr-status-tests--suffix-command 'herdr-status-dispatch key)))
      (should (commandp bound))
      (should (eq bound offered)))))

(ert-deftest herdr-status-dispatch-closes-on-a-second-question-mark ()
  (should (eq 'transient-quit-one
              (herdr-status-tests--suffix-command 'herdr-status-dispatch "?")))
  (should (eq #'herdr-status-dispatch (keymap-lookup herdr-status-mode-map "?"))))

(ert-deftest herdr-herd-dispatch-offers-only-real-commands ()
  (dolist (key '("a" "A" "r" "d" "b" "R"))
    (should (commandp (herdr-status-tests--suffix-command 'herdr-herd-dispatch key)))))

(ert-deftest herdr-transient-keeps-the-anchor-memex-appends-after ()
  "`memex-herdr-setup' appends after the suffix keyed i and only when the
key it wants is free, so taking either silently costs the transcript entry."
  (should (herdr-status-tests--suffix-command 'herdr-transient "i"))
  (should-not (herdr-status-tests--suffix-command 'herdr-transient "v")))

(ert-deftest herdr-transient-shares-the-keys-of-the-actions-the-dashboard-has ()
  "Two menus disagreeing on the key for one action is worse than either."
  (pcase-dolist (`(,key ,dashboard ,global)
                 '(("R" herdr-status-rename herdr-transient--rename)
                   ("x" herdr-status-stop herdr-transient--stop)))
    (should (eq dashboard (keymap-lookup herdr-status-mode-map key)))
    (should (eq global (herdr-status-tests--suffix-command 'herdr-transient key)))))

;;;; Herds

(defmacro herdr-status-tests--with-herds (herds &rest body)
  "Run BODY with the fixture agents in HERDS, herd names keyed by agent name.
Herd membership is the terminal labels herdr reports, so a herd is set up
by giving the terminals the fixture agents run in a herd."
  (declare (indent 1) (debug (form body)))
  `(let ((entries (herdr-status-tests--entries))
         (table ,herds))
     (cl-letf (((symbol-function 'herdr-status-tests--entries)
                (lambda ()
                  (mapcar (lambda (entry)
                            (if-let* ((herd (cdr (assoc (alist-get 'name entry)
                                                        table))))
                                (cons (cons 'tokens
                                            (cons (cons 'herd herd)
                                                  (alist-get 'tokens entry)))
                                      entry)
                              entry))
                          entries))))
       ,@body)))

(defun herdr-status-tests--herd-section (name)
  "Return the section drawing the herd called NAME."
  (or (seq-find (lambda (section)
                  (and (eq (oref section type) 'herdr-status-herd)
                       (equal (oref section value) name)))
                (herdr-status--sections magit-root-section))
      (error "No section for herd %s" name)))

(ert-deftest herdr-status-draws-no-herds-section-without-a-herd ()
  (herdr-status-tests--with-herds nil
    (herdr-status-tests--with-dashboard
      (goto-char (point-min))
      (should-not (search-forward "Herds" nil t)))))

(ert-deftest herdr-status-draws-a-herd-with-its-live-members ()
  (herdr-status-tests--with-herds
      '(("api-review" . "refactor") ("docs" . "refactor"))
    (herdr-status-tests--with-dashboard
      (let ((herds (herdr-status-tests--section-text "Herds 1")))
        (should (string-match-p "refactor  · 2 members" herds))
        (should (string-match-p "api-review" herds))
        (should (string-match-p "docs" herds))))))

(ert-deftest herdr-status-draws-a-plain-terminal-in-its-herd ()
  (cl-letf* ((terminals (herdr-status-tests--terminals))
             ((symbol-function 'herdr-status-tests--terminals)
              (lambda ()
                (mapcar (lambda (terminal)
                          (if (equal (alist-get 'address terminal) "t9")
                              (cons '(labels (name . "shell") (ws . "herdr.el")
                                             (herd . "refactor"))
                                    terminal)
                            terminal))
                        terminals))))
    (herdr-status-tests--with-dashboard
      (let ((section (herdr-status-tests--herd-section "refactor")))
        (should (equal '(herdr-status-terminal)
                       (mapcar (lambda (child) (oref child type))
                               (oref section children))))
        (should (string-match-p "shell" (herdr-status-tests--herd-text "refactor")))))))

(defun herdr-status-tests--herd-text (name)
  "Return the text the section drawing the herd NAME covers."
  (let ((section (herdr-status-tests--herd-section name)))
    (buffer-substring-no-properties (oref section start) (oref section end))))

(ert-deftest herdr-status-leaves-an-unlabelled-agent-out-of-every-herd ()
  (herdr-status-tests--with-herds '(("api-review" . "refactor"))
    (herdr-status-tests--with-dashboard
      (should (string-match-p "refactor  · 1 member"
                              (herdr-status-tests--section-text "Herds 1")))
      (let ((herd (herdr-status-tests--herd-text "refactor")))
        (should (string-match-p "api-review" herd))
        (should-not (string-match-p "beta-work" herd))
        (should-not (string-match-p "docs" herd))))))

(ert-deftest herdr-status-resume-reads-a-past-session-of-the-row-s-worktrees ()
  (herdr-status-tests--with-dashboard
    (let ((started (herdr-agent--make-session :pane "t8"))
          read starts)
      (cl-letf (((symbol-function 'herdr-status--worktrees)
                 (lambda (_directory) '("/tmp/main/" "/tmp/proj/" "/tmp/wt/")))
                ((symbol-function 'herdr-agent-read-session-among)
                 (lambda (kind directories)
                   (push (list kind directories) read)
                   '("past" . "/tmp/wt/")))
                ((symbol-function 'herdr-agent-start-session)
                 (lambda (kind name &rest arguments)
                   (push (list kind name (plist-get arguments :workspace)
                               (plist-get arguments :project-root)
                               (plist-get arguments :args)
                               (plist-get arguments :wait))
                         starts)
                   started))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (should (re-search-forward "⌬ codex" nil t))
        (herdr-status-resume (herdr-status--new-harness))
        (should (equal read '(("codex" ("/tmp/proj/" "/tmp/main/" "/tmp/wt/")))))
        (should (equal starts '(("codex" nil "herdr.el" "/tmp/wt/"
                                 ("resume" "past") nil))))))))

(ert-deftest herdr-status-restart-resumes-the-agent-in-a-fresh-terminal ()
  (herdr-status-tests--with-dashboard
    (let ((started (herdr-agent--make-session :pane "t7"))
          stopped starts)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (target) (push target stopped)))
                ((symbol-function 'herdr-agent-start-session)
                 (lambda (kind name &rest arguments)
                   (push (list kind name (plist-get arguments :workspace)
                               (plist-get arguments :project-root)
                               (plist-get arguments :args)
                               (plist-get arguments :wait))
                         starts)
                   started))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (goto-char (point-max))
        (re-search-backward "api-review")
        (herdr-status-restart)
        (should (equal stopped '(("/tmp/hc.sock" . "t1"))))
        (should (equal starts
                       '(("claude" "api-review" "herdr.el" "/tmp/proj/"
                          ("--resume" "s1") nil))))))))

(ert-deftest herdr-status-branch-forks-the-conversation-beside-the-agent ()
  (herdr-status-tests--with-dashboard
    (let ((started (herdr-agent--make-session :pane "t9"))
          stopped starts marked)
      (cl-letf (((symbol-function 'herdr-agent-stop)
                 (lambda (target) (push target stopped)))
                ((symbol-function 'herdr-agent-mark-branch)
                 (lambda (session parent) (push (cons session parent) marked)))
                ((symbol-function 'herdr-agent-start-session)
                 (lambda (kind name &rest arguments)
                   (push (list kind name (plist-get arguments :workspace)
                               (plist-get arguments :project-root)
                               (plist-get arguments :args))
                         starts)
                   started))
                ((symbol-function 'herdr-status-request-refresh) #'ignore))
        (goto-char (point-max))
        (re-search-backward "api-review")
        (should (eq (herdr-status-branch) started))
        (should-not stopped)
        (should (equal starts
                       '(("claude" "branch-api-review" "herdr.el" "/tmp/proj/"
                          ("--resume" "s1" "--fork-session")))))
        (should (equal marked `((,started . "api-review"))))))))

(ert-deftest herdr-status-branch-refuses-a-harness-that-cannot-branch ()
  (herdr-status-tests--with-dashboard
    (let ((herdr-agent-harnesses
           (cons '("claude" :arguments ((start) (resume "--resume" :reference)))
                 herdr-agent-harnesses)))
      (cl-letf (((symbol-function 'herdr-agent-start-session)
                 (lambda (&rest _) (error "Started a branch"))))
        (goto-char (point-max))
        (re-search-backward "api-review")
        (should-error (herdr-status-branch) :type 'user-error)))))

(ert-deftest herdr-agent-harnesses-branch-by-their-native-fork ()
  (should (equal (herdr-agent--native-args "codex" 'branch "s1") '("fork" "s1")))
  (should (equal (herdr-agent--native-args "pi" 'branch "s1") '("--fork" "s1")))
  (should (equal (herdr-agent--native-args "omp" 'branch "s1") '("--fork" "s1"))))

(ert-deftest herdr-status-new-agent-in-a-herd-s-section-joins-that-herd ()
  (herdr-status-tests--with-herds '(("api-review" . "refactor"))
    (herdr-status-tests--with-dashboard
      (let ((started (herdr-agent--make-session :pane "t9"))
            enlisted)
        (cl-letf (((symbol-function 'herdr-agent-start)
                   (lambda (&rest _) started))
                  ((symbol-function 'herdr-herd-enlist)
                   (lambda (session herd) (push (cons session herd) enlisted)))
                  ((symbol-function 'herdr-status-refresh) #'ignore))
          (goto-char (oref (herdr-status-tests--herd-section "refactor") start))
          (herdr-status-new-agent "claude")
          (should (equal enlisted `((,started . "refactor"))))
          (goto-char (point-max))
          (re-search-backward "api-review")
          (should-not (herdr-herd--section-value 'herdr-status-herd))
          (herdr-status-new-agent "claude")
          (should (= (length enlisted) 1)))))))

(ert-deftest herdr-status-keeps-a-herd-collapsed-across-a-refresh ()
  (herdr-status-tests--with-herds '(("api-review" . "refactor"))
    (herdr-status-tests--with-dashboard
      (should-not (oref (herdr-status-tests--herd-section "refactor") hidden))
      (magit-section-hide (herdr-status-tests--herd-section "refactor"))
      (herdr-status-refresh)
      (should (oref (herdr-status-tests--herd-section "refactor") hidden))
      (magit-section-show (herdr-status-tests--herd-section "refactor"))
      (herdr-status-refresh)
      (should-not (oref (herdr-status-tests--herd-section "refactor") hidden)))))

(ert-deftest herdr-status-visiting-shows-the-agent-without-moving-herdr ()
  (herdr-status-tests--with-dashboard
    (let (switched visited)
      (cl-letf (((symbol-function 'herdr-agent-switch)
                 (lambda (target) (setq switched target)))
                ((symbol-function 'herdr-visit)
                 (lambda (entry) (setq visited entry))))
        (goto-char (point-min))
        (should (re-search-forward "^ +● api-review" nil t))
        (herdr-status-visit)
        (should-not switched)
        (should (equal "t1" (alist-get 'terminal_id visited)))))))

(ert-deftest herdr-status-visiting-with-a-prefix-moves-herdr-too ()
  "A prefix argument makes the visit go through `herdr-agent-switch'."
  (herdr-status-tests--with-dashboard
    (let (switched visited)
      (cl-letf (((symbol-function 'herdr-agent-switch)
                 (lambda (target) (setq switched target)))
                ((symbol-function 'herdr-visit)
                 (lambda (entry) (setq visited entry))))
        (goto-char (point-min))
        (should (re-search-forward "^ +● api-review" nil t))
        (let ((current-prefix-arg '(4)))
          (call-interactively #'herdr-status-visit))
        (should-not visited)
        (should (equal '("/tmp/hc.sock" . "t1") switched))))))

(ert-deftest herdr-status-stopping-lets-go-of-the-buffer-before-the-terminal ()
  "A stopped terminal leaves its buffer showing a dead process, so
Emacs releases the attachment first and the two go together."
  (herdr-status-tests--with-dashboard
    (let (calls)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'herdr-agent-resolve-session)
                 (lambda (_target) 'session))
                ((symbol-function 'herdr-agent-detach)
                 (lambda (session) (push (list 'detach session) calls)))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (target) (push (list 'stop target) calls))))
        (goto-char (point-min))
        (should (re-search-forward "^ +● api-review" nil t))
        (herdr-status-stop))
      (should (equal '((detach session)
                       (stop ("/tmp/hc.sock" . "t1")))
                     (nreverse calls))))))

(ert-deftest herdr-status-stopping-an-unattached-agent-still-closes-its-terminal ()
  (herdr-status-tests--with-dashboard
    (let (calls)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'herdr-agent-resolve-session)
                 (lambda (_target) (user-error "Unknown agent: t1")))
                ((symbol-function 'herdr-agent-detach)
                 (lambda (&rest _) (ert-fail "detached what was not attached")))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (target) (push (list 'stop target) calls))))
        (goto-char (point-min))
        (should (re-search-forward "^ +● api-review" nil t))
        (herdr-status-stop))
      (should (equal '((stop ("/tmp/hc.sock" . "t1"))) calls)))))

(ert-deftest herdr-status-declining-the-question-stops-nothing ()
  (herdr-status-tests--with-dashboard
    (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) nil))
              ((symbol-function 'herdr-agent-stop)
               (lambda (&rest _) (ert-fail "stopped without being told to")))
              ((symbol-function 'herdr-agent-detach)
               (lambda (&rest _) (ert-fail "detached without being told to"))))
      (goto-char (point-min))
      (should (re-search-forward "^ +● api-review" nil t))
      (herdr-status-stop))))

(ert-deftest herdr-status-detaching-leaves-the-terminal-running ()
  (herdr-status-tests--with-dashboard
    (let (calls)
      (cl-letf (((symbol-function 'herdr-agent-resolve-session)
                 (lambda (_target) 'session))
                ((symbol-function 'herdr-agent-detach)
                 (lambda (session) (push (list 'detach session) calls)))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (&rest _) (ert-fail "detaching closed the terminal"))))
        (goto-char (point-min))
        (should (re-search-forward "^ +● api-review" nil t))
        (herdr-status-detach))
      (should (equal '((detach session)) calls)))))

(ert-deftest herdr-status-detaching-what-emacs-never-attached-says-so ()
  (herdr-status-tests--with-dashboard
    (cl-letf (((symbol-function 'herdr-agent-resolve-session)
               (lambda (_target) (user-error "Unknown agent: t1")))
              ((symbol-function 'herdr-agent-detach)
               (lambda (&rest _) (ert-fail "detached what was not attached"))))
      (goto-char (point-min))
      (should (re-search-forward "^ +● api-review" nil t))
      (herdr-status-detach))))

(ert-deftest herdr-status-detaching-lets-go-of-the-terminal-shown-for-the-agent ()
  "A terminal buffer the lifecycle does not hold is let go of as well."
  (herdr-status-tests--with-dashboard
    (dolist (session '(nil session))
      (let ((buffer (generate-new-buffer " *herdr detached terminal*"))
            calls)
        (with-current-buffer buffer
          (setq-local herdr-terminal-id "t1"
                      herdr-terminal-server-key "/tmp/hc.sock"))
        (make-process :name "herdr-detached-terminal" :buffer buffer
                      :command '("sleep" "30") :noquery t)
        (unwind-protect
            (progn
              (cl-letf (((symbol-function 'herdr-agent-resolve-session)
                         (lambda (_target)
                           (or session (user-error "Unknown agent: t1"))))
                        ((symbol-function 'herdr-agent-detach)
                         (lambda (held) (push held calls)))
                        ((symbol-function 'herdr-agent-stop)
                         (lambda (&rest _) (ert-fail "detaching closed the terminal"))))
                (goto-char (point-min))
                (should (re-search-forward "^ +● api-review" nil t))
                (herdr-status-detach))
              (should-not (buffer-live-p buffer))
              (should (equal calls (and session '(session)))))
          (when (buffer-live-p buffer)
            (let ((kill-buffer-query-functions nil))
              (kill-buffer buffer))))))))

;;;; Region

(defun herdr-status-tests--select (from to)
  "Mark the dashboard rows from the one matching FROM to the one matching TO."
  (goto-char (point-min))
  (should (re-search-forward from nil t))
  (push-mark (line-beginning-position) t t)
  (should (re-search-forward to nil t))
  (end-of-line))

(ert-deftest herdr-status-reads-a-region-from-the-top-of-the-dashboard ()
  (herdr-status-tests--with-dashboard
    (transient-mark-mode 1)
    (push-mark (point-min) t t)
    (goto-char (point-max))
    (should (eq (magit-section-at (point-min)) magit-root-section))
    (should-not (magit-region-sections))))

(ert-deftest herdr-status-stopping-a-region-stops-every-agent-it-shows ()
  (herdr-status-tests--with-dashboard
    (let (stopped questions)
      (cl-letf (((symbol-function 'yes-or-no-p)
                 (lambda (question) (push question questions) t))
                ((symbol-function 'herdr-agent-resolve-session)
                 (lambda (_target) (user-error "Unknown agent")))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (target) (push target stopped))))
        (transient-mark-mode 1)
        (herdr-status-tests--select "^ +● api-review" "^ +. docs")
        (herdr-status-stop)
        (should (equal (nreverse stopped)
                       '(("/tmp/hc.sock" . "t1") ("/tmp/hc.sock" . "t2"))))
        (should (equal questions '("Stop api-review, docs? ")))
        (should-not (region-active-p))))))

(ert-deftest herdr-status-detaching-a-region-lets-go-of-every-agent-it-shows ()
  (herdr-status-tests--with-dashboard
    (let (detached)
      (cl-letf (((symbol-function 'herdr-agent-resolve-session)
                 (lambda (target) (cdr target)))
                ((symbol-function 'herdr-agent-detach)
                 (lambda (session) (push session detached)))
                ((symbol-function 'herdr-agent-stop)
                 (lambda (&rest _) (ert-fail "detaching closed the terminal"))))
        (transient-mark-mode 1)
        (herdr-status-tests--select "^ +● api-review" "^ +. docs")
        (herdr-status-detach)
        (should (equal (nreverse detached) '("t1" "t2")))))))

(ert-deftest herdr-status-closing-a-region-closes-its-agents-and-terminals ()
  (herdr-status-tests--with-dashboard
    (let (closes)
      (cl-letf (((symbol-function 'herdr-agent-close-terminal)
                 (lambda (terminal) (push terminal closes)))
                ((symbol-function 'herdr-agent-resolve-session)
                 (lambda (&rest _) (user-error "none")))
                ((symbol-function 'yes-or-no-p) (lambda (&rest _) t))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (transient-mark-mode 1)
        (herdr-status-tests--select "^ +. beta-work" "^Terminals ")
        (herdr-status-close-terminal)
        (should (equal closes '("t3")))
        (magit-section-show (magit-current-section))
        (herdr-status-tests--select "^ +. beta-work" "shell")
        (herdr-status-close-terminal)
        (should (equal (nreverse closes) '("t3" "t3" "t9")))))))

(defun herdr-status-tests--project-root (&optional directory)
  "Return the fixture project holding DIRECTORY."
  (let ((directory (file-name-as-directory (expand-file-name directory))))
    (seq-find (lambda (root) (string-prefix-p root directory))
              '("/tmp/proj/nested/" "/tmp/proj/" "/tmp/other/"))))

(ert-deftest herdr-project-status-scopes-sections-and-preserves-recent-history ()
  (let* ((herdr-project-root-function #'herdr-status-tests--project-root)
         (terminals (append (butlast (herdr-status-tests--terminals))
                            '(((address . "t9") (labels (name . "shell"))
                               (cwd . "/tmp/proj/")
                               (foreground (cwd . "/tmp/proj/src/")))
                              ((address . "t10") (cwd . "/tmp/proj/")
                               (foreground (cwd . "/tmp/other/")))
                              ((address . "t11") (cwd . "/tmp/proj/nested/"))))))
    (herdr-status-tests--with-dashboard
      (save-window-excursion
        (let ((herdr-status-buffer-name (buffer-name))
              (herdr-status-sections-functions
               (list (lambda (entries &rest _)
                       (should (= (length entries) 2))))))
          (setq default-directory "/tmp/proj/src/"
                herdr--recent-session-targets
                '(("/tmp/hc.sock" . "t3") ("/tmp/hc.sock" . "t1")))
          (cl-letf (((symbol-function 'herdr-terminals) (lambda () terminals)))
            (herdr-project-status)
            (herdr-status-refresh))
          (should (string-match-p "/tmp/proj/" header-line-format))
          (should (string-match-p "Agents 2" (buffer-string)))
          (should (string-match-p "Recent 1" (buffer-string)))
          (should (string-match-p "Terminals 1" (buffer-string)))
          (should-not (string-match-p "beta-work\\|t10\\|t11" (buffer-string)))
          (should (equal herdr--recent-session-targets
                         '(("/tmp/hc.sock" . "t3")
                           ("/tmp/hc.sock" . "t1")))))))))

(ert-deftest herdr-project-status-captures-the-caller-and-toggles-repeatedly ()
  (let ((herdr-project-root-function #'herdr-status-tests--project-root))
    (herdr-status-tests--with-dashboard
      (save-window-excursion
        (let ((herdr-status-buffer-name (buffer-name)))
          (setq default-directory "/tmp/other/")
          (with-temp-buffer
            (setq default-directory "/tmp/proj/src/")
            (herdr-project-status))
          (should (equal default-directory "/tmp/proj/"))
          (should (string-match-p "Agents 2" (buffer-string)))
          (herdr-status-clear-filters)
          (should (string-match-p "Agents 2" (buffer-string)))
          (dotimes (_ 2)
            (herdr-status-toggle-project)
            (should (string-match-p "Global" header-line-format))
            (should (string-match-p "Agents 3" (buffer-string)))
            (herdr-status-toggle-project)
            (should (equal default-directory "/tmp/proj/"))
            (should (string-match-p "Agents 2" (buffer-string))))
          (with-temp-buffer
            (setq default-directory "/tmp/other/")
            (herdr-project-status))
          (should (string-match-p "Agents 1" (buffer-string)))
          (should (string-match-p "beta-work" (buffer-string)))
          (with-temp-buffer
            (setq default-directory "/tmp/proj/src/")
            (herdr-status))
          (should (string-match-p "Global" header-line-format))
          (herdr-status-toggle-project)
          (should (string-match-p "Agents 2" (buffer-string))))))))

(ert-deftest herdr-project-status-scopes-the-terminals-by-where-they-work ()
  (let ((herdr-project-root-function #'herdr-status-tests--project-root)
        (terminal (copy-tree '((address . "t9") (labels (name . "shell"))
                               (cwd . "/tmp/proj/src/")))))
    (herdr-status-tests--with-dashboard
      (save-window-excursion
        (let ((herdr-status-buffer-name (buffer-name)))
          (setq default-directory "/tmp/proj/")
          (cl-letf (((symbol-function 'herdr-sessions) (lambda () nil))
                    ((symbol-function 'herdr-terminals) (lambda () (list terminal))))
            (herdr-project-status)
            (should (string-match-p "Terminals 1" (buffer-string)))
            (setf (alist-get 'foreground terminal) '((cwd . "/tmp/other/")))
            (herdr-status-refresh)
            (should-not (string-match-p "Terminals" (buffer-string)))
            (herdr-status-toggle-project)
            (should (string-match-p "Terminals 1" (buffer-string)))))))))

(ert-deftest herdr-workspace-status-shows-the-terminals-labelled-with-it ()
  (herdr-status-tests--with-dashboard
    (save-window-excursion
      (let ((herdr-status-buffer-name (buffer-name)))
        (herdr-workspace-status "other")
        (should (string-match-p "Workspace other" header-line-format))
        (should (string-match-p "Agents 1" (buffer-string)))
        (should (string-match-p "beta-work" (buffer-string)))
        (should-not (string-match-p "Terminals" (buffer-string)))
        (herdr-workspace-status "herdr.el")
        (should (string-match-p "Agents 2" (buffer-string)))
        (should (string-match-p "Terminals 1" (buffer-string)))
        (should (eq (symbol-value (herdr-status--columns-variable))
                    herdr-status-workspace-columns))
        (herdr-status-toggle-project)
        (should (string-match-p "Global" header-line-format))
        (should (string-match-p "Agents 3" (buffer-string)))))))

(ert-deftest herdr-project-status-scopes-the-readers-that-offer-a-target ()
  (let ((herdr-project-root-function #'herdr-status-tests--project-root))
    (herdr-status-tests--with-dashboard
      (save-window-excursion
        (let ((herdr-status-buffer-name (buffer-name)))
          (setq default-directory "/tmp/proj/src/")
          (herdr-project-status)
          (should (equal (mapcar #'herdr--entry-label (herdr-entries-in-scope))
                         '("api-review" "docs")))
          (should (equal (mapcar #'herdr--entry-label (herdr-herd-live-agents))
                         '("api-review" "docs")))
          (should (equal (mapcar #'herdr--entry-label (herdr-status-switch-agents))
                         '("api-review" "docs")))
          (herdr-status-toggle-project)
          (should (equal (mapcar #'herdr--entry-label (herdr-entries-in-scope))
                         '("api-review" "docs" "beta-work"))))))))

(ert-deftest herdr-project-status-rejects-a-missing-project-before-changing-view ()
  (let ((herdr-project-root-function (lambda (&optional _) nil)))
    (cl-letf (((symbol-function 'herdr-repository-root) #'ignore))
      (herdr-status-tests--with-dashboard
        (let ((herdr-status-buffer-name (buffer-name))
              (text (buffer-string)))
          (should-error (herdr-project-status) :type 'user-error)
          (should-error (herdr-status-toggle-project) :type 'user-error)
          (should (equal text (buffer-string)))
          (should (string-match-p "Global" header-line-format)))))))

(ert-deftest herdr-status-waits-for-what-holds-its-rows ()
  "An inhibitor keeps the redraw off the buffer until it lets go."
  (herdr-status-tests--with-dashboard
    (let ((held t)
          (herdr-status--deferred-timer nil)
          (herdr-status-redraw-inhibit-functions nil))
      (add-hook 'herdr-status-redraw-inhibit-functions (lambda () held))
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert "field-holds-this\n"))
      (herdr-status-refresh)
      (should (eq herdr-status--deferred 'fetch))
      (should (string-match-p "field-holds-this" (buffer-string)))
      (herdr-status--redraw-deferred)
      (should (eq herdr-status--deferred 'fetch))
      (should herdr-status--deferred-timer)
      (setq held nil)
      (cl-letf (((symbol-function 'current-idle-time)
                 (lambda () (seconds-to-time 60))))
        (herdr-status--redraw-deferred))
      (should-not herdr-status--deferred)
      (should-not herdr-status--deferred-timer)
      (should-not (string-match-p "field-holds-this" (buffer-string))))))

(ert-deftest herdr-status-a-cached-redraw-does-not-outrank-a-waiting-fetch ()
  "The retry asks herdr again where the redraw that waited would have."
  (herdr-status-tests--with-dashboard
    (let ((herdr-status--deferred-timer nil)
          (herdr-status-redraw-inhibit-functions (list (lambda () t))))
      (unwind-protect
          (progn
            (herdr-status-refresh)
            (should (eq herdr-status--deferred 'fetch))
            (herdr-status--redraw t)
            (should (eq herdr-status--deferred 'fetch))
            (setq herdr-status--deferred nil)
            (herdr-status--redraw t)
            (should (eq herdr-status--deferred 'cached)))
        (when herdr-status--deferred-timer
          (cancel-timer herdr-status--deferred-timer))))))

(ert-deftest herdr-status-new-agent-starts-from-outside-the-dashboard ()
  (with-temp-buffer
    (let (started)
      (cl-letf (((symbol-function 'herdr-agent-start)
                 (lambda (kind _name &rest arguments)
                   (setq started (list kind (plist-get arguments :project-root)
                                       (plist-get arguments :args)
                                       (plist-get arguments :workspace)))
                   'session)))
        (should (eq (herdr-status-new-agent "claude" "/tmp/wt/" '("--x"))
                    'session)))
      (should (equal started '("claude" "/tmp/wt/" ("--x") nil))))))

(ert-deftest herdr-status-new-agent-passes-its-name-and-environment ()
  (with-temp-buffer
    (let (started)
      (cl-letf (((symbol-function 'herdr-agent-start)
                 (lambda (kind name &rest arguments)
                   (setq started (list kind name (plist-get arguments :env)))
                   'session)))
        (herdr-status-new-agent "claude" "/tmp/wt/" nil nil "scout"
                                '((ANTHROPIC_BASE_URL . ""))))
      (should (equal started '("claude" "scout" ((ANTHROPIC_BASE_URL . ""))))))))

(ert-deftest herdr-status-env-alist-keeps-empty-values ()
  (should (equal (herdr-status--env-alist '("ANTHROPIC_BASE_URL=" "A=b=c"))
                 '((ANTHROPIC_BASE_URL . "") (A . "b=c"))))
  (should-error (herdr-status--env-alist '("NOVALUE")) :type 'user-error)
  (should-error (herdr-status--env-alist '("=x")) :type 'user-error))

(ert-deftest herdr-status-new-menu-launches-the-scope-with-the-harness-s-flags ()
  (let (launched)
    (cl-letf (((symbol-function 'herdr-status-new-agent)
               (lambda (&rest arguments) (setq launched arguments))))
      (herdr-status-new-menu-start
       '(:harness "codex" :name "scout" :root "/tmp/wt/" :env ((X . "1"))
         :extra "--search -c 'a=b c'")
       '("--sandbox=read-only"))
      (should (equal launched '("codex" "/tmp/wt/"
                                ("--sandbox=read-only" "--search" "-c" "a=b c")
                                nil "scout" ((X . "1")))))
      (herdr-status-new-menu-resume '(:harness "claude") nil)
      (should (equal launched '("claude" nil nil t nil nil))))))

(ert-deftest herdr-status-harness-flags-prompt-by-description-and-complete-candidates ()
  (let ((candidates '(("--model=" . ignore))))
    (should (equal (herdr-status--harness-flag-spec '("-m" "model" "--model=") candidates)
                   '("-m" "model" "--model=" :prompt "Model: "
                     :reader herdr-status--read-harness-value)))
    (should (equal (herdr-status--harness-flag-spec
                    '("-p" "permission mode" "--permission-mode=" :choices ("plan"))
                    candidates)
                   '("-p" "permission mode" "--permission-mode=" :choices ("plan")
                     :prompt "Permission mode: ")))
    (should (equal (herdr-status--harness-flag-spec
                    '("-m" "model" "--model=" :prompt "Which: " :reader own) candidates)
                   '("-m" "model" "--model=" :prompt "Which: " :reader own)))))

(defun herdr-status-tests--menu-keys ()
  "Return the keys of the open menu's suffixes."
  (mapcar (lambda (suffix) (oref suffix key)) transient--suffixes))

(defun herdr-status-tests--menu-infix (key)
  "Return the open menu's suffix on KEY."
  (seq-find (lambda (suffix) (equal (oref suffix key) key)) transient--suffixes))

(ert-deftest herdr-status-new-menu-keeps-a-configuration-per-harness ()
  (with-temp-buffer
    (cl-letf (((symbol-function 'herdr-status--new-harness) (lambda () "codex"))
              ((symbol-function 'herdr-status--new-agent-root) (lambda () "/tmp/proj/"))
              ((symbol-function 'transient-save-values) #'ignore))
      (let ((transient-values
             (list (list 'herdr-status-new-menu-harnesses
                         (cons "claude" (list :args '("--model=opus")
                                              :env '((A . "")) :extra "--x")))))
            (herdr-status--new-menu-set nil))
        (unwind-protect
            (progn
              (transient-setup 'herdr-status-new-menu nil nil
                               :scope (herdr-status--new-menu-scope))
              (should (member "-s" (herdr-status-tests--menu-keys)))
              (should-not (member "-d" (herdr-status-tests--menu-keys)))
              (dolist (key '("n" "N"))
                (should (eq (oref (herdr-status-tests--menu-infix key) command)
                            'herdr-status-new-menu-start)))
              (should-not (transient-get-value))
              (let ((harness (herdr-status-tests--menu-infix "-h")))
                (should (equal (oref harness value) "codex"))
                (should (equal (transient-infix-read harness) "pi"))
                (transient-infix-set harness "claude"))
              (transient--init-transient)
              (should (member "-d" (herdr-status-tests--menu-keys)))
              (should-not (member "-s" (herdr-status-tests--menu-keys)))
              (should (equal (transient-get-value) '("--model=opus")))
              (should (equal (oref (herdr-status-tests--menu-infix "-e") value)
                             '((A . ""))))
              (should (equal (oref (herdr-status-tests--menu-infix "-w") value)
                             "/tmp/proj/"))
              (herdr-status--new-menu-put :env '((B . "1")))
              (transient-set-value transient--prefix)
              (should (equal (herdr-status--new-menu-config "claude")
                             '(:args ("--model=opus") :env ((B . "1")) :extra "--x")))
              (should (equal (cdr (assoc "claude" (alist-get 'herdr-status-new-menu-harnesses
                                                             transient-values)))
                             '(:args ("--model=opus") :env ((A . "")) :extra "--x")))
              (transient-save-value transient--prefix)
              (should (equal (cdr (assoc "claude" (alist-get 'herdr-status-new-menu-harnesses
                                                             transient-values)))
                             '(:args ("--model=opus") :env ((B . "1")) :extra "--x"))))
          (transient-quit-all))))))

(ert-deftest herdr-status-n-offers-the-worktrees-of-the-repository ()
  (let* ((repo (file-name-as-directory (file-truename (make-temp-file "herdr-repo" t))))
         (tree (concat repo ".worktrees/wt/")))
    (unwind-protect
        (let ((default-directory repo))
          (call-process "git" nil nil nil "init" "-q")
          (call-process "git" nil nil nil "-c" "user.name=t" "-c" "user.email=t@t"
                        "commit" "-q" "--allow-empty" "-m" "init")
          (call-process "git" nil nil nil "worktree" "add" "-q" ".worktrees/wt")
          (should (equal (herdr-status--worktrees repo) (list repo tree)))
          (should-not (herdr-status--worktrees temporary-file-directory))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt collection &rest _)
                       (should (equal collection
                                      (mapcar #'abbreviate-file-name (list repo tree))))
                       (abbreviate-file-name tree))))
            (should (equal (herdr-status-read-worktree repo) tree))))
      (delete-directory repo t))))

(defvar native-comp-enable-subr-trampolines)

(ert-deftest herdr-status-automatic-refresh-draws-as-the-reads-arrive ()
  (let* ((native-comp-enable-subr-trampolines nil)
         (herdr-socket-path "/tmp/herdr-status-rounds.sock")
         (herdr--recent-session-targets nil)
         (herdr-session-functions '(herdr-agent-sessions))
         (herdr-project-root-function #'ignore)
         (herdr--repository-roots (make-hash-table :test #'equal))
         (herdr-status-sections '(agents terminals))
         (herdr-status-auto-refresh t)
         (herdr-status--timer nil)
         (refreshed 0)
         (herdr-status-refresh-hook (list (lambda () (cl-incf refreshed))))
         (directory (file-name-as-directory (make-temp-file "herdr-rounds-project" t)))
         (requests nil)
         (settled nil)
         (roots nil)
         (waits nil)
         (buffer (generate-new-buffer " *herdr-status-rounds*"))
         (reply (lambda (method)
                  (pcase method
                    ("terminal.list"
                     `((terminals ((address . "term_alpha")
                                   (status (app . "claude") (state . "idle"))
                                   (labels (name . "roundsworker"))
                                   (cwd . ,directory)))))
                    (_ '((ok . t))))))
         (settle (lambda ()
                   (dotimes (_ 30)
                     (when-let* ((request (seq-find (lambda (request)
                                                      (not (memq request settled)))
                                                    (reverse requests))))
                       (push request settled)
                       (funcall (nth 3 request) (funcall reply (nth 1 request)))))))
         (shown (lambda (regexp)
                  (with-current-buffer buffer
                    (let ((case-fold-search t))
                      (string-match-p regexp (buffer-substring-no-properties
                                              (point-min) (point-max))))))))
    (unwind-protect
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window)))
                  ((symbol-function 'herdr-status--input-busy-p) #'ignore)
                  ((symbol-function 'herdr-request-async)
                   (lambda (method params callback &optional errback _timeout)
                     (push (list (herdr-socket-file) method params callback errback) requests)
                     t))
                  ((symbol-function 'herdr-repository-root-async)
                   (lambda (directory callback &optional _errback)
                     (push (cons directory callback) roots)))
                  ((symbol-function 'herdr--send-request)
                   (lambda (&rest _)
                     (push 'herdr--send-request waits)
                     (signal 'herdr-error (list "no herdr socket"))))
                  ((symbol-function 'herdr--read-line)
                   (lambda (&rest _) (push 'herdr--read-line waits) nil))
                  ((symbol-function 'herdr--await)
                   (lambda (&rest _) (push 'herdr--await waits) nil))
                  ((symbol-function 'process-file)
                   (lambda (&rest _) (push 'process-file waits) 1))
                  ((symbol-function 'process-lines)
                   (lambda (&rest _) (push 'process-lines waits) nil))
                  ((symbol-function 'shell-command-to-string)
                   (lambda (&rest _) (push 'shell-command-to-string waits) ""))
                  ((symbol-function 'call-process-region)
                   (lambda (&rest _) (push 'call-process-region waits) 1))
                  ((symbol-function 'call-process)
                   (lambda (&rest _) (push 'call-process waits) 1))
                  ((symbol-function 'accept-process-output)
                   (lambda (&rest _) (push 'accept-process-output waits) nil)))
          (with-current-buffer buffer
            (setq herdr--recent-session-targets
                  (list (cons (herdr-server-key) "term_alpha")))
            (herdr-status-mode)
            (herdr-status-request-refresh t)
            (should (timerp herdr-status--timer))
            (cancel-timer herdr-status--timer)
            (herdr-status--refresh-buffers)
            (herdr-status-redraw-cached)
            (setq refreshed 0)
            (should-not waits)
            (should (assoc (herdr-socket-file) requests))
            (funcall settle)
            (should (funcall shown "roundsworker"))
            (should (= refreshed 0))
            (should (equal (mapcar (lambda (root) (herdr--repository-key (car root))) roots)
                           (list directory)))
            (should (eq (gethash directory herdr--repository-roots 'missing) 'missing))
            (should-not (funcall shown "roundsroot"))
            (puthash directory "/src/roundsroot" herdr--repository-roots)
            (funcall (cdar roots) "/src/roundsroot")
            (should (funcall shown "roundsworker.*roundsroot"))
            (should (= refreshed 1))
            (should (equal herdr--recent-session-targets
                           (list (cons (herdr-server-key) "term_alpha"))))
            (let ((asked (mapcar (lambda (request) (list (nth 1 request) (nth 2 request)))
                                 requests)))
              (should asked)
              (should (equal asked (seq-uniq asked))))
            (should-not waits)))
      (when herdr-status--timer
        (cancel-timer herdr-status--timer)
        (setq herdr-status--timer nil))
      (kill-buffer buffer)
      (delete-directory directory t))))

(ert-deftest herdr-status-automatic-refresh-supersedes-pending-cached-rounds ()
  (let* ((native-comp-enable-subr-trampolines nil)
         (herdr-socket-path "/tmp/herdr-status-supersede.sock")
         (requests nil)
         (draws nil)
         (refreshed 0)
         (herdr-status-refresh-hook (list (lambda () (cl-incf refreshed)))))
    (with-temp-buffer
      (cl-letf (((symbol-function 'herdr-request-async)
                 (lambda (method params callback &optional errback _timeout)
                   (push (list method params callback errback) requests)
                   t))
                ((symbol-function 'herdr-status--redraw-round)
                 (lambda (_buffer &optional cached)
                   (push (if cached 'cached 'fetch) draws)
                   (condition-case nil
                       (herdr-request "agent.list")
                     (herdr-error nil)))))
        (herdr-status--refresh-rounds t)
        (herdr-status--refresh-rounds)
        (should (equal draws '(fetch cached)))
        (should (= (length requests) 2))
        (funcall (nth 2 (car (last requests))) '((agents)))
        (should (equal draws '(fetch cached)))
        (should (= refreshed 0))
        (funcall (nth 2 (car requests)) '((agents)))
        (should (equal draws '(fetch fetch cached)))
        (should (= refreshed 1))))))

(provide 'herdr-status-tests)
;;; herdr-status-tests.el ends here

(ert-deftest herdr-status-redraw-cached-renders-without-fetching ()
  (let ((herdr-status-auto-refresh t)
        (herdr-status--timer nil)
        (fetches 0)
        (stamp "cached-marker-absent"))
    (herdr-status-tests--with-dashboard
      (unwind-protect
          (cl-letf* ((collect (symbol-function 'herdr-status--collect-entries))
                     ((symbol-function 'herdr-status--collect-entries)
                      (lambda () (cl-incf fetches) (funcall collect)))
                     (herdr-status-sections-functions
                      (list (lambda (&rest _) (insert stamp "\n")))))
            (setq stamp "cached-marker-present")
            (should (herdr-status-redraw-cached))
            (should (= fetches 0))
            (should (string-match-p "cached-marker-present"
                                    (buffer-substring-no-properties
                                     (point-min) (point-max))))
            (should (seq-find (lambda (entry) (alist-get 'agent entry))
                              (herdr-status-cached-agents)))
            (setq stamp "cached-marker-later")
            (should-not (herdr-status-redraw-cached (lambda () nil)))
            (should-not (string-match-p "cached-marker-later"
                                        (buffer-substring-no-properties
                                         (point-min) (point-max))))
            (should (timerp herdr-status--timer))
            (should (= fetches 0))
            (let ((herdr-status-auto-refresh nil))
              (should (herdr-status-redraw-cached))
              (should-not (string-match-p "cached-marker-later"
                                          (buffer-substring-no-properties
                                           (point-min) (point-max))))))
        (when herdr-status--timer
          (cancel-timer herdr-status--timer)
          (setq herdr-status--timer nil))))))

(ert-deftest herdr-status-rows-name-the-branch-of-a-repository-directory ()
  (let* ((root (make-temp-file "herdr-status-branch" t))
         (repo (file-name-as-directory (expand-file-name "app" root))))
    (make-directory (expand-file-name ".git" repo) t)
    (with-temp-file (expand-file-name ".git/HEAD" repo)
      (insert "ref: refs/heads/feat/branch-column\n"))
    (unwind-protect
        (herdr-status-tests--with-dashboard
          (let ((herdr-status-nerd-font t)
                (herdr-status-global-columns '(terminal branch directory)))
            (cl-letf (((symbol-function 'herdr-sessions)
                       (lambda ()
                         (mapcar (lambda (entry)
                                   (if (equal (alist-get 'name entry) "api-review")
                                       (cons (cons 'foreground_cwd repo) entry)
                                     entry))
                                 (herdr-status-tests--entries)))))
              (herdr-status-refresh))
            (goto-char (point-min))
            (should (re-search-forward
                     (concat "^ +● api-review .*\uea85 t1 "
                             "+\uf126 feat/branch-column +\uea83 "
                             (regexp-quote (abbreviate-file-name repo)) "$")
                     nil t))
            (goto-char (point-min))
            (should (re-search-forward
                     "^ +. +docs .*\uea85 t2 +\uea83 /tmp/proj/$"
                     nil t))))
      (delete-directory root t))))

(ert-deftest herdr-status-draws-unicode-glyphs-at-text-size-out-of-the-box ()
  (should-not (eval (car (get 'herdr-status-nerd-font 'standard-value)) t))
  (should-not (plist-get (cdr (car (face-default-spec 'herdr-status-nerd-glyph)))
                         :height)))

(ert-deftest herdr-status-takes-the-nerd-font-glyphs-down-to-the-text ()
  (let ((herdr-status-nerd-font t))
    (let ((column (herdr-status--harness-column '((agent . "claude")) 6)))
      (should (memq 'herdr-status-nerd-glyph
                    (ensure-list (get-text-property 0 'font-lock-face column)))))
    (let ((cell (herdr-status--field-column 'directory "/tmp/x/" 7)))
      (should (memq 'herdr-status-nerd-glyph
                    (ensure-list (get-text-property 0 'font-lock-face cell))))
      (should-not (memq 'herdr-status-nerd-glyph
                        (ensure-list
                         (get-text-property (1- (length cell))
                                            'font-lock-face cell))))))
  (let ((herdr-status-nerd-font nil))
    (should-not (memq 'herdr-status-nerd-glyph
                      (ensure-list
                       (get-text-property
                        0 'font-lock-face
                        (herdr-status--harness-column '((agent . "claude")) 6)))))))

(ert-deftest herdr-status-marks-the-message-field-with-the-harness-it-writes-to ()
  (let ((herdr-status-nerd-font t)
        (target '("/servers/a.sock" . "shared")))
    (cl-letf (((symbol-function 'herdr-agent-find)
               (lambda (_server _terminal) nil))
              ((symbol-function 'herdr-sessions)
               (lambda ()
                 `(((server_key . "/servers/a.sock") (terminal_id . "shared")
                    (agent . "codex"))))))
      (let ((prefix (herdr-message--field-prefix target)))
        (should (string-prefix-p "" prefix))
        (should (equal (get-text-property 0 'face prefix)
                       '(herdr-status-nerd-glyph herdr-status-harness-codex)))))
    (cl-letf (((symbol-function 'herdr-agent-find)
               (lambda (_server _terminal)
                 (herdr-agent--make-session :kind "claude"))))
      (let ((prefix (herdr-message--field-prefix target)))
        (should (string-prefix-p "" prefix))
        (should (equal (get-text-property 0 'face prefix)
                       '(herdr-status-nerd-glyph herdr-status-harness-claude)))))
    (cl-letf (((symbol-function 'herdr-agent-find)
               (lambda (_server _terminal)
                 (herdr-agent--make-session :kind "pi"))))
      (should-not (herdr-message--field-prefix target)))))

(ert-deftest herdr-status-field-glyphs-fall-back-to-what-the-display-shows ()
  (let ((herdr-status-nerd-font t)
        (herdr-status-field-glyphs '((branch "" "⎇" "@") (directory "⌂" ""))))
    (cl-letf (((symbol-function 'char-displayable-p) (lambda (_char) t)))
      (should (equal (herdr-status-field-glyph 'branch) "")))
    (cl-letf (((symbol-function 'char-displayable-p)
               (lambda (char) (not (memq char '(#xf126))))))
      (should (equal (herdr-status-field-glyph 'branch) "⎇")))
    (cl-letf (((symbol-function 'char-displayable-p)
               (lambda (char) (< char 128))))
      (should (equal (herdr-status-field-glyph 'branch) "@"))
      (should (equal (herdr-status-field-glyph 'directory) ""))
      (should (equal (herdr-status--field-column 'directory "/tmp/x/" 7) "/tmp/x/")))
    (should (equal (herdr-status-field-glyph 'pane) ""))
    (should (equal (herdr-status--field-column 'branch nil 4) "      "))
    (should-not (herdr-status--field-column 'branch nil 0))))

(ert-deftest herdr-status-draws-the-model-an-agent-reports ()
  (let* ((reported '((agent . "claude") (terminal_id . "t1")
                     (tokens . ((model . "Opus 5")))))
         (blank '((agent . "codex") (terminal_id . "t2")
                  (tokens . ((model . "")))))
         (silent '((agent . "pi") (terminal_id . "t3"))))
    (should (equal (herdr-status--model reported) "Opus 5"))
    (should-not (herdr-status--model blank))
    (should-not (herdr-status--model silent))
    (should (equal (herdr-status--model-key silent) ""))
    (let* ((entries (list reported silent))
           (widths (herdr-status--widths entries))
           (cells (lambda (entry)
                    (string-join
                     (delq nil (herdr-status--trailing-columns
                                entry widths nil))
                     "  "))))
      (should (= (herdr-status-field-width widths 'model) (string-width "Opus 5")))
      (should (string-match-p "Opus 5" (funcall cells reported)))
      (should-not (string-match-p "Opus 5" (funcall cells silent))))
    (let* ((widths (herdr-status--widths (list silent)))
           (columns (herdr-status--trailing-columns
                            silent widths nil)))
      (should (zerop (herdr-status-field-width widths 'model)))
      (should-not (nth 3 columns)))))

(ert-deftest herdr-status-splits-the-effort-off-the-model ()
  (let ((suffixed '((tokens . ((model . "Opus 5.5/xhigh")))))
        (own '((tokens . ((model . "Opus 5.5/xhigh") (effort . "low")))))
        (provider '((tokens . ((model . "anthropic/claude-sonnet")))))
        (bare '((tokens . ((model . "Opus 5.5"))))))
    (should (equal (herdr-status--model suffixed) "Opus 5.5"))
    (should (equal (herdr-status--effort suffixed) "xhigh"))
    (should (equal (herdr-status--effort own) "low"))
    (should (equal (herdr-status--model provider) "anthropic/claude-sonnet"))
    (should-not (herdr-status--effort provider))
    (should (equal (herdr-status--model bare) "Opus 5.5"))
    (should-not (herdr-status--effort bare))))

(ert-deftest herdr-status-draws-the-context-window-an-agent-reports ()
  (let* ((reported '((agent . "claude") (terminal_id . "t1")
                     (tokens . ((context . "136k/200k")))))
         (blank '((agent . "codex") (terminal_id . "t2")
                  (tokens . ((context . "")))))
         (silent '((agent . "pi") (terminal_id . "t3"))))
    (should (equal (herdr-status--context reported) "136k/200k"))
    (should-not (herdr-status--context blank))
    (should-not (herdr-status--context silent))
    (let* ((entries (list reported silent))
           (widths (herdr-status--widths entries))
           (cells (string-join
                   (delq nil (herdr-status--trailing-columns
                              reported widths nil))
                   "  ")))
      (should (= (herdr-status-field-width widths 'context) (string-width "136k/200k")))
      (should (string-match-p "136k/200k" cells)))
    (let ((widths (herdr-status--widths (list silent))))
      (should (zerop (herdr-status-field-width widths 'context))))))

(ert-deftest herdr-status-dates-an-agent-from-the-revision-it-was-seen-moving-to ()
  (let* ((herdr-status--revisions (make-hash-table :test #'equal))
         (herdr-status-updated-formats '("%H:%M" . "%b %e"))
         (agent (list '(agent . "claude") '(terminal_id . "t1")
                      (cons 'revision 3)))
         (silent '((agent . "pi") (terminal_id . "t2")))
         (today (decode-time))
         (morning (encode-time `(0 15 9 ,@(seq-subseq today 3 6) nil -1 nil)))
         (noon (encode-time `(0 0 12 ,@(seq-subseq today 3 6) nil -1 nil))))
    (cl-letf (((symbol-function 'current-time) (lambda () morning)))
      (herdr-status--stamp-revisions (list agent silent)))
    (should-not (herdr-status--updated silent))
    (cl-letf (((symbol-function 'current-time) (lambda () noon)))
      (herdr-status--stamp-revisions (list agent))
      (should-not (herdr-status--updated agent))
      (setf (alist-get 'revision agent) 4)
      (should-not (herdr-status--updated-time agent))
      (herdr-status--stamp-revisions (list agent))
      (should (equal (herdr-status--updated-time agent) noon)))
    (should (equal (herdr-status--updated agent)
                   (format-time-string "%H:%M" noon)))
    (should (string-lessp (herdr-status--updated-key agent)
                          (herdr-status--updated-key silent)))))

(ert-deftest herdr-status-takes-the-updated-time-a-function-answers-with ()
  (let* ((herdr-status--revisions (make-hash-table :test #'equal))
         (told (encode-time '(0 30 8 1 11 2026 nil nil t)))
         (agent '((agent . "claude") (terminal_id . "t1")
                  (revision . 3)))
         (herdr-status-updated-functions
          (list (lambda (entry) (and (equal (alist-get 'terminal_id entry) "t1") told)))))
    (herdr-status--stamp-revisions (list agent))
    (should (equal (herdr-status--updated-time agent) told))
    (should-not (herdr-status--updated-time
                 '((agent . "pi") (terminal_id . "t2")
                   (revision . 1))))))

(ert-deftest herdr-status-context-glyph-takes-the-nearest-step ()
  (let ((herdr-status-context-glyphs '(("e") ("q") ("h") ("t") ("f")))
        (herdr-status-field-glyphs '((context "%"))))
    (should (equal (herdr-status-field-glyph 'context "0/200k") "e"))
    (should (equal (herdr-status-field-glyph 'context "1k/200k") "e"))
    (should (equal (herdr-status-field-glyph 'context "30k/200k") "q"))
    (should (equal (herdr-status-field-glyph 'context "60k/200k") "q"))
    (should (equal (herdr-status-field-glyph 'context "80k/200k") "h"))
    (should (equal (herdr-status-field-glyph 'context "100k/200k") "h"))
    (should (equal (herdr-status-field-glyph 'context "150k/200k") "t"))
    (should (equal (herdr-status-field-glyph 'context "199k/200k") "t"))
    (should (equal (herdr-status-field-glyph 'context "200k/200k") "f"))
    (should (equal (herdr-status-field-glyph 'context "300k/200k") "f"))
    (should (equal (herdr-status-field-glyph 'context "lots") "%"))
    (should (equal (herdr-status-field-glyph 'context) "%"))
    (should (string-prefix-p
             "h" (substring-no-properties
                  (herdr-status--field-column 'context "100k/200k" 9))))))

(ert-deftest herdr-status-sorts-agents-by-the-share-of-their-window ()
  (should (equal (herdr-status--context-key
                  '((tokens . ((context . "136k/200k")))))
                 "068"))
  (should (equal (herdr-status--context-key
                  '((tokens . ((context . "536k/1M")))))
                 "054"))
  (should (equal (herdr-status--context-key
                  '((tokens . ((context . "940/200k")))))
                 "000"))
  (should (equal (herdr-status--context-key '((terminal_id . "t1"))) ""))
  (should (equal (herdr-status--context-key
                  '((tokens . ((context . "half full")))))
                 "")))

(ert-deftest herdr-status-new-agent-takes-its-harness-and-place-from-point ()
  (herdr-status-tests--with-dashboard
    (let ((herdr-status-new-harness "claude")
          starts)
      (cl-letf (((symbol-function 'herdr-agent-start)
                 (lambda (kind name &rest arguments)
                   (should (equal (plist-member arguments :wait) '(:wait nil)))
                   (push (append (list kind name (plist-get arguments :project-root)
                                       (plist-get arguments :workspace))
                                 (and (plist-get arguments :args)
                                      (list (plist-get arguments :args))))
                         starts)))
                ((symbol-function 'herdr-status-refresh) #'ignore))
        (goto-char (point-min))
        (should-not (herdr-status-entry-at-point))
        (should (equal (herdr-status--new-harness) "claude"))
        (let ((herdr-status--project-root "/tmp/scoped/"))
          (herdr-status-new-agent))
        (should (equal (car starts) '("claude" nil "/tmp/scoped/" nil)))
        (let ((herdr-status--workspace "scoped-ws"))
          (herdr-status-new-agent nil "/tmp/r/"))
        (should (equal (car starts) '("claude" nil "/tmp/r/" "scoped-ws")))

        (should (re-search-forward "⌬ codex" nil t))
        (should (equal (alist-get 'agent (herdr-status-entry-at-point)) "codex"))
        (should (equal (herdr-status--new-harness) "codex"))
        (herdr-status-new-agent)
        (should (equal (car starts) '("codex" nil "/tmp/proj/" "herdr.el")))

        (herdr-status-new-agent "pi")
        (should (equal (car starts) '("pi" nil "/tmp/proj/" "herdr.el")))

        (herdr-status-new-agent "codex" "/tmp/proj/.worktrees/x" '("go"))
        (should (equal (car starts) '("codex" nil "/tmp/proj/.worktrees/x" "herdr.el" ("go"))))

        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt _collection &rest _)
                     (if (string-prefix-p "Harness" prompt) "claude" "/tmp/proj/"))))
          (call-interactively #'herdr-status-new-agent-of-harness))
        (should (equal (car starts) '("claude" nil "/tmp/proj/" "herdr.el")))))))

(ert-deftest herdr-status-keeps-a-root-section-when-a-first-draw-fails ()
  (with-temp-buffer
    (herdr-status-mode)
    (cl-letf (((symbol-function 'herdr-status--widths)
               (lambda (&rest _) (error "Broken column"))))
      (should-error (herdr-status--draw t)))
    (should (oref (magit-current-section) end))))

(ert-deftest herdr-status-keeps-a-root-section-when-a-draw-fails-partway ()
  (herdr-status-tests--with-dashboard
    (cl-letf (((symbol-function 'herdr-status--insert-agents)
               (lambda (&rest _) (error "Broken row"))))
      (should-error (herdr-status--draw t)))
    (should (oref (magit-current-section) end))))

(ert-deftest herdr-status-quit-returns-past-other-dashboards ()
  (save-window-excursion
    (delete-other-windows)
    (let ((file (generate-new-buffer "*file*"))
          (first (generate-new-buffer "*dashboard-1*"))
          (second (generate-new-buffer "*dashboard-2*")))
      (unwind-protect
          (progn
            (dolist (dashboard (list first second))
              (with-current-buffer dashboard (herdr-status-mode)))
            (switch-to-buffer file)
            (switch-to-buffer first)
            (switch-to-buffer second)
            (herdr-status-quit)
            (should (eq (window-buffer) file)))
        (mapc #'kill-buffer (list file first second))))))

(ert-deftest herdr-status-quit-deletes-a-window-made-for-the-dashboard ()
  (save-window-excursion
    (delete-other-windows)
    (let ((dashboard (generate-new-buffer " *dashboard*")))
      (unwind-protect
          (let ((window (display-buffer dashboard '(display-buffer-pop-up-window))))
            (with-current-buffer dashboard (herdr-status-mode))
            (select-window window)
            (herdr-status-quit)
            (should-not (window-live-p window)))
        (kill-buffer dashboard)))))
