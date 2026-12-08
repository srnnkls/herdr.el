;;; herdr-herd-tests.el --- Tests for herdr-herd.el -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:
;;   emacs -Q --batch -L . -l herdr-herd-tests.el -f ert-run-tests-batch-and-exit
;;
;; Every herdr-core call is stubbed, so no core is contacted and no
;; terminal is labelled or sent to.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdr-herd)

(defvar herdr-herd-tests--repositories
  '(("/tmp/projects/herdr.el/.worktrees/feat-native/" . "/tmp/projects/herdr.el/")
    ("/tmp/projects/sira/scopes/active/durable-compaction/" . "/tmp/projects/sira/")
    ("/tmp/projects/memex/" . "/tmp/projects/memex/")
    ("/tmp/projects/nmnm/" . "/tmp/projects/nmnm/")
    ("/tmp/dotfiles/" . "/tmp/dotfiles/"))
  "What git reports as the shared repository of each test directory.")

(defun herdr-herd-tests--entry (cwd title &rest keys)
  "Return an agent entry in CWD whose terminal shows TITLE.
KEYS may carry `:agent', `:name', `:status', `:terminal' and `:herd', the
herd its terminal is labelled with."
  (let ((agent (or (plist-get keys :agent) "claude")))
    `((kind . "herdr")
      (server_key . "/tmp/hc.sock")
      (agent . ,agent)
      (agent_status . ,(or (plist-get keys :status) "idle"))
      (name . ,(plist-get keys :name))
      (tokens . ,(append '((ws . "tropos"))
                         (and (plist-get keys :herd)
                              `((herd . ,(plist-get keys :herd))))))
      (terminal_title_stripped . ,title)
      (terminal_id . ,(or (plist-get keys :terminal) "t1"))
      (cwd . ,cwd))))

(defun herdr-herd-tests--target (entry)
  "Return the target a prompt to ENTRY is recorded under."
  (cons "/tmp/hc.sock" (alist-get 'terminal_id entry)))

(defvar herdr-herd-tests--labels nil
  "Labels the stubs recorded, newest first, as (TERMINAL . LABELS).")

(defvar herdr-herd-tests--agent-renames nil
  "Agent renames the stubs recorded, newest first.")

(defvar herdr-herd-tests--prompts nil
  "Prompts the stubs recorded, newest first, as (TARGET . TEXT).")

(defvar herdr-herd-tests--runs nil
  "Keyword arguments of each `herdr-api-terminal-run' call, newest first.")

(defmacro herdr-herd-tests--with-stubs (agents &rest body)
  "Run BODY with AGENTS as the live terminals and every herdr-core call stubbed."
  (declare (indent 1) (debug (form body)))
  `(let ((herdr-herd-tests--labels nil)
         (herdr-herd-tests--agent-renames nil)
         (herdr-herd-tests--prompts nil)
         (herdr-herd-tests--runs nil))
     (cl-letf (((symbol-function 'herdr-sessions) (lambda () ,agents))
               ((symbol-function 'herdr-herd-terminals) (lambda () ,agents))
               ((symbol-function 'herdr-agent--repository)
                (lambda (directory)
                  (cdr (assoc directory herdr-herd-tests--repositories))))
               ((symbol-function 'herdr-agent--occupied-names) (lambda (_) nil))
               ((symbol-function 'herdr-api-terminal-label)
                (lambda (labels terminal)
                  (push (cons terminal labels) herdr-herd-tests--labels)
                  nil))
               ((symbol-function 'herdr-api-terminal-run)
                (lambda (&rest keys)
                  (push keys herdr-herd-tests--runs)
                  nil))
               ((symbol-function 'herdr-agent-rename)
                (lambda (target name)
                  (push (cons target name) herdr-herd-tests--agent-renames)
                  name))
               ((symbol-function 'herdr-agent-prompt)
                (lambda (target text)
                  (push (cons target text) herdr-herd-tests--prompts)
                  text))
               ((symbol-function 'herdr-status-refresh) #'ignore))
       ,@body)))

;;;; Membership

(ert-deftest herdr-herd-a-name-with-whitespace-is-refused ()
  (should (herdr-herd--valid-name-p "refactor"))
  (should-not (herdr-herd--valid-name-p "two words")))

(ert-deftest herdr-herd-joining-labels-the-herd-and-renames-nothing ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one")))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-add (list entry) "refactor")
      (should (equal '(("t1" (herd . "refactor")))
                     herdr-herd-tests--labels))
      (should-not herdr-herd-tests--agent-renames))))

(ert-deftest herdr-herd-leaving-removes-the-herd-label ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-remove entry)
      (should (equal '(("t1" (herd . "")))
                     herdr-herd-tests--labels)))))

;;;; Reading the herds

(ert-deftest herdr-herd-herds-come-from-the-labels-terminals-carry ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                      :terminal "t1" :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "b" :name "two"
                                      :terminal "t2" :herd "refactor"))
        (loose (herdr-herd-tests--entry "/tmp/dotfiles/" "c" :name "three"
                                        :terminal "t3")))
    (herdr-herd-tests--with-stubs (list one two loose)
      (should (equal '("refactor") (herdr-herd-names)))
      (should (equal '("one" "two")
                     (mapcar (lambda (entry) (alist-get 'name entry))
                             (herdr-herd-member-entries "refactor"))))
      (should-not (herdr-herd-of-entry loose)))))

(ert-deftest herdr-herd-an-empty-herd-label-is-no-herd ()
  (should-not (herdr-herd-of-entry '((tokens (herd . ""))))))

(ert-deftest herdr-herd-herds-come-out-in-name-order ()
  (let ((z (herdr-herd-tests--entry "/tmp/dotfiles/" "z" :name "z"
                                    :terminal "t1" :herd "zeta"))
        (a (herdr-herd-tests--entry "/tmp/projects/nmnm/" "a" :name "a"
                                    :terminal "t2" :herd "alpha")))
    (herdr-herd-tests--with-stubs (list z a)
      (should (equal '("alpha" "zeta") (herdr-herd-names))))))

(ert-deftest herdr-herd-a-closed-terminal-leaves-the-herd-it-was-in ()
  (herdr-herd-tests--with-stubs nil
    (should-not (herdr-herd-names))
    (should-not (herdr-herd-member-entries "refactor"))))

(ert-deftest herdr-herd-the-herd-comes-from-the-agent-at-point ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                        :herd "refactor")))
    (cl-letf (((symbol-function 'herdr-herd--section-value)
               (lambda (type)
                 (when (eq type 'herdr-status-agent) entry))))
      (should (equal "refactor" (herdr-herd-at-point))))))

(ert-deftest herdr-herd-live-agents-are-the-terminals-in-scope ()
  (let ((agent (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"))
        (bare '((kind . "buffer") (name . "scratch"))))
    (herdr-herd-tests--with-stubs (list agent bare)
      (should (equal (list agent) (herdr-herd-live-agents))))))

;;;; Deriving an agent name

(ert-deftest herdr-agent-derived-names-carry-the-repository-and-the-task ()
  (pcase-dolist
      (`(,cwd ,title ,expected)
       '(("/tmp/projects/herdr.el/.worktrees/feat-native/"
          "improve-search-navigation-display" "herdr-el-improve-search")
         ("/tmp/projects/memex/"
          "Incremental index building cost model" "memex-incremental-index")
         ("/tmp/projects/memex/"
          "two-phase-checkpoint-state" "memex-two-phase")
         ("/tmp/projects/sira/scopes/active/durable-compaction/"
          "feat/unified-kv-model branch changes" "sira-unified-kv")
         ("/tmp/dotfiles/"
          "Doom Emacs cooked package with SPC o keybindings"
          "dotfiles-doom-emacs")
         ("/tmp/projects/nmnm/" "nmnm" "nmnm")))
    (herdr-herd-tests--with-stubs nil
      (should (equal expected
                     (herdr-agent-derive-name
                      (herdr-herd-tests--entry cwd title)))))))

(ert-deftest herdr-agent-derived-names-stay-inside-herdr-s-grammar ()
  (herdr-herd-tests--with-stubs nil
    (let ((name (herdr-agent-derive-name
                 (herdr-herd-tests--entry
                  "/tmp/projects/memex/"
                  "Extraordinarily Long Title Of Considerable Length Indeed"))))
      (should (herdr-agent--name-valid-p name))
      (should (<= (length name) 32)))))

(ert-deftest herdr-agent-derived-names-fall-back-to-the-harness-without-a-title ()
  (herdr-herd-tests--with-stubs nil
    (should (equal "claude"
                   (herdr-agent-derive-name
                    (herdr-herd-tests--entry nil nil))))))

;;;; Joining

(ert-deftest herdr-herd-enlisting-labels-at-once-and-welcomes-once-ready ()
  (let* ((session (herdr-agent--make-session
                   :server "/tmp/hc.sock" :kind "claude" :terminal "t2"
                   :project "/tmp/projects/nmnm/"))
         (old (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :terminal "t1"
                                       :herd "refactor"))
         (new (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :terminal "t2" :herd "refactor"))
         (agents (list old))
         (herdr-agent-ready-functions nil))
    (herdr-herd-tests--with-stubs agents
      (herdr-herd-enlist session "refactor")
      (should (equal '(("t2" (herd . "refactor")))
                     herdr-herd-tests--labels))
      (should-not herdr-herd-tests--prompts)
      (setq agents (list old new))
      (run-hook-with-args 'herdr-agent-ready-functions 'another-session)
      (should-not herdr-herd-tests--prompts)
      (run-hook-with-args 'herdr-agent-ready-functions session)
      (should (string-match-p
               "you are nmnm in terminal t2"
               (cdr (assoc (herdr-herd-tests--target new)
                           herdr-herd-tests--prompts))))
      (should-not herdr-agent-ready-functions))))

(ert-deftest herdr-herd-adding-the-same-agent-twice-labels-nothing ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index work"
                                        :name "one" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-add (list entry) "refactor")
      (should-not herdr-herd-tests--labels))))

(ert-deftest herdr-herd-a-name-with-whitespace-never-reaches-herdr-core ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one")))
    (herdr-herd-tests--with-stubs (list entry)
      (should-error (herdr-herd-add (list entry) "two words") :type 'user-error)
      (should-not herdr-herd-tests--labels))))

(ert-deftest herdr-herd-an-entry-without-a-terminal-is-skipped ()
  (let ((entry '((name . "ghost"))))
    (herdr-herd-tests--with-stubs nil
      (herdr-herd-add (list entry) "refactor")
      (should-not herdr-herd-tests--labels))))

(ert-deftest herdr-herd-joining-tells-the-joiner-the-roster-and-the-others-one-line ()
  (let ((old (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :terminal "t1"
                                      :herd "refactor"))
        (new (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :terminal "t2")))
    (herdr-herd-tests--with-stubs (list old new)
      (herdr-herd-add (list new) "refactor")
      (let ((to-old (cdr (assoc (herdr-herd-tests--target old)
                                herdr-herd-tests--prompts)))
            (to-new (cdr (assoc (herdr-herd-tests--target new)
                                herdr-herd-tests--prompts))))
        (should (equal 2 (length herdr-herd-tests--prompts)))
        (should (equal "[herd refactor] two (claude, t2) joined." to-old))
        (should (string-match-p "you are two" to-new))
        (should (string-match-p "hc send" to-new))
        (should (string-match-p "^  t1 +one " to-new))))))

(ert-deftest herdr-herd-the-roster-carries-what-protocol-functions-add ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :herd "refactor"))
        (herdr-herd-protocol-functions
         (list (lambda (herd) (format "Extra about %s." herd))
               #'ignore)))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-announce "refactor")
      (should (string-match-p "\nExtra about refactor\\.\n"
                              (cdr (car herdr-herd-tests--prompts)))))))

(ert-deftest herdr-herd-leaving-tells-the-others-one-line ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :terminal "t1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :terminal "t2"
                                      :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one two)
      (herdr-herd-remove two)
      (should (equal (list (cons (herdr-herd-tests--target one)
                                 "[herd refactor] two left."))
                     herdr-herd-tests--prompts)))))

(ert-deftest herdr-herd-announcing-tells-every-member-of-its-peers ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :terminal "t1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :terminal "t2"
                                      :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one two)
      (herdr-herd-announce "refactor")
      (let ((texts (mapcar #'cdr herdr-herd-tests--prompts)))
        (should (equal 2 (length texts)))
        (should (seq-find (lambda (text)
                            (and (string-match-p "you are one" text)
                                 (string-match-p "^  t2 +two " text)))
                          texts))
        (should (seq-find (lambda (text)
                            (and (string-match-p "you are two" text)
                                 (string-match-p "^  t1 +one " text)))
                          texts))))))

(ert-deftest herdr-herd-the-roster-tells-a-member-the-raw-cli-form ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one)
      (herdr-herd-announce "refactor")
      (let ((text (cdr (car herdr-herd-tests--prompts))))
        (should (string-match-p "hc label \\$HC_TERMINAL_ID herd=" text))
        (should (string-match-p "hc send" text))))))

(ert-deftest herdr-herd-announcing-skips-an-agent-mid-turn ()
  (let ((busy (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :terminal "t1"
                                       :status "working" :herd "refactor"))
        (idle (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :name "two" :terminal "t2"
                                       :herd "refactor")))
    (herdr-herd-tests--with-stubs (list busy idle)
      (herdr-herd-announce "refactor")
      (should (equal 1 (length herdr-herd-tests--prompts)))
      (should (string-match-p "you are two"
                              (cdr (car herdr-herd-tests--prompts)))))))

(ert-deftest herdr-herd-sending-tells-sent-functions-who-got-what ()
  (let ((idle (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :terminal "t1"
                                       :herd "refactor"))
        (busy (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :name "two" :terminal "t2"
                                       :status "working" :herd "refactor"))
        (seen nil))
    (herdr-herd-tests--with-stubs (list idle busy)
      (let ((herdr-herd-sent-functions
             (list (lambda (entry text)
                     (push (cons (alist-get 'name entry) text) seen)))))
        (herdr-herd-broadcast "refactor" "ping"))
      (should (equal seen '(("one" . "ping")))))))

(ert-deftest herdr-herd-broadcast-reaches-only-the-idle-members ()
  (let ((idle (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :terminal "t1"
                                       :herd "refactor"))
        (busy (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :name "two" :terminal "t2"
                                       :status "blocked" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list idle busy)
      (herdr-herd-broadcast "refactor" "ping")
      (should (equal (list (cons (herdr-herd-tests--target idle) "ping"))
                     herdr-herd-tests--prompts)))))

;;;; Dissolving

(ert-deftest herdr-herd-dissolving-removes-every-member-s-label ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :terminal "t1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :terminal "t2"
                                      :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one two)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
        (herdr-herd-dissolve "refactor"))
      (should (equal '(("t1" (herd . ""))
                       ("t2" (herd . "")))
                     (sort herdr-herd-tests--labels
                           (lambda (a b) (string< (car a) (car b)))))))))

;;;; Children of a lead

(ert-deftest herdr-herd-a-child-run-names-its-lead-and-outlives-it ()
  (herdr-herd-tests--with-stubs nil
    (herdr-herd--call-as-child
     "t1" (lambda () (herdr-api-terminal-run :argv '("claude") :no-parent t
                                             :labels '((ws . "tropos")))))
    (let ((keys (car herdr-herd-tests--runs)))
      (should (equal "t1" (plist-get keys :parent)))
      (should (eq t (plist-get keys :outlive-parent)))
      (should-not (plist-member keys :no-parent))
      (should (equal '((ws . "tropos")) (plist-get keys :labels))))
    (herdr-api-terminal-run :argv '("claude") :no-parent t)
    (should (eq t (plist-get (car herdr-herd-tests--runs) :no-parent)))))

(ert-deftest herdr-herd-starting-a-member-is-a-child-only-with-a-lead ()
  (let* ((lead (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :terminal "t1"
                                        :herd "refactor"))
         (started nil)
         (enlisted nil))
    (herdr-herd-tests--with-stubs (list lead)
      (cl-letf (((symbol-function 'herdr-agent-start)
                 (lambda (kind _name &rest _keys)
                   (herdr-api-terminal-run :argv (list kind) :no-parent t)
                   (setq started kind)))
                ((symbol-function 'herdr-herd-enlist)
                 (lambda (session herd) (push (cons session herd) enlisted))))
        (herdr-herd-start "refactor" "codex")
        (should (eq t (plist-get (car herdr-herd-tests--runs) :no-parent)))
        (should-not (plist-get (car herdr-herd-tests--runs) :parent))
        (herdr-herd-start "refactor" "codex" lead)
        (should (equal "t1" (plist-get (car herdr-herd-tests--runs) :parent)))
        (should (equal "codex" started))
        (should (equal '(("codex" . "refactor") ("codex" . "refactor"))
                       enlisted))))))

(ert-deftest herdr-herd-a-child-is-asked-for-by-prefix-or-switch ()
  (let ((current-prefix-arg nil)
        (transient-current-command nil))
    (should-not (herdr-herd--as-child-p))
    (let ((current-prefix-arg '(4)))
      (should (herdr-herd--as-child-p)))))

(provide 'herdr-herd-tests)
;;; herdr-herd-tests.el ends here
