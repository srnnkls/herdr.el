;;; herdr-herd-tests.el --- Tests for herdr-herd.el -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:
;;   emacs -Q --batch -L . -l herdr-herd-tests.el -f ert-run-tests-batch-and-exit
;;
;; Every herdr call is stubbed, so no server is contacted and no pane is
;; reported on or prompted.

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
KEYS may carry `:agent', `:name', `:status', `:session', `:pane', `:label',
`:herd', the herd its pane is in, and `:on', the herdr session the agent
runs on."
  (let ((agent (or (plist-get keys :agent) "claude"))
        (session (or (plist-get keys :session) "session-1")))
    `((kind . "herdr")
      (session . ,(or (plist-get keys :on) "alpha"))
      (server_key . "/tmp/alpha.sock")
      (agent . ,agent)
      (agent_status . ,(or (plist-get keys :status) "idle"))
      (agent_session . ((agent . ,agent) (kind . "id")
                        (source . ,(concat "herdr:" agent))
                        (value . ,session)))
      (name . ,(plist-get keys :name))
      (pane_label . ,(plist-get keys :label))
      (tokens . ,(and (plist-get keys :herd)
                      `((herd . ,(plist-get keys :herd)))))
      (terminal_title_stripped . ,title)
      (terminal_id . ,(concat "term-" session))
      (pane_id . ,(or (plist-get keys :pane) "w1:p1"))
      (cwd . ,cwd))))

(defvar herdr-herd-tests--renames nil
  "Pane renames the stubs recorded, newest first, as (PANE . LABEL).")

(defvar herdr-herd-tests--reports nil
  "Metadata reports the stubs recorded, newest first, as (PANE . TOKENS).")

(defvar herdr-herd-tests--agent-renames nil
  "Agent renames the stubs recorded, newest first.")

(defvar herdr-herd-tests--prompts nil
  "Prompts the stubs recorded, newest first.")

(defmacro herdr-herd-tests--with-stubs (agents &rest body)
  "Run BODY with AGENTS as the live agents and every herdr call stubbed."
  (declare (indent 1) (debug (form body)))
  `(let ((herdr-herd-tests--renames nil)
         (herdr-herd-tests--reports nil)
         (herdr-herd-tests--agent-renames nil)
         (herdr-herd-tests--prompts nil))
     (cl-letf (((symbol-function 'herdr-sessions) (lambda () ,agents))
               ((symbol-function 'herdr-agent--repository)
                (lambda (directory)
                  (cdr (assoc directory herdr-herd-tests--repositories))))
               ((symbol-function 'herdr-agent--occupied-names) (lambda (_) nil))
               ((symbol-function 'herdr-api-pane-rename)
                (lambda (pane &rest keys)
                  (push (cons pane (plist-get keys :label))
                        herdr-herd-tests--renames)
                  nil))
               ((symbol-function 'herdr-api-pane-report-metadata)
                (lambda (pane source &rest keys)
                  (should (equal source herdr-herd-metadata-source))
                  (push (cons pane (plist-get keys :tokens))
                        herdr-herd-tests--reports)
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

;;;; The label a pane carries

(ert-deftest herdr-herd-a-label-word-is-read-and-rewritten-in-place ()
  (should (equal "finished,exited"
                 (herdr-herd-label-token "herd:limen notify:finished,exited wip"
                                         "notify:")))
  (should-not (herdr-herd-label-token "herd:limen wip" "notify:"))
  (should-not (herdr-herd-label-token nil "notify:"))
  (should (equal "herd:limen notify:prompt wip"
                 (herdr-herd-label-with-token
                  "herd:limen notify:finished,exited wip" "notify:" "prompt")))
  (should (equal "herd:limen wip notify:prompt"
                 (herdr-herd-label-with-token "herd:limen wip" "notify:" "prompt")))
  (should (equal "herd:limen wip"
                 (herdr-herd-label-with-token
                  "herd:limen notify:finished wip" "notify:" nil)))
  (should (equal "notify:prompt"
                 (herdr-herd-label-with-token nil "notify:" "prompt")))
  (should-not (herdr-herd-label-with-token "notify:finished" "notify:" nil)))

(ert-deftest herdr-herd-a-name-with-whitespace-is-refused ()
  (should (herdr-herd--valid-name-p "refactor"))
  (should-not (herdr-herd--valid-name-p "two words")))

(ert-deftest herdr-herd-joining-reports-the-herd-and-id-and-renames-nothing ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :label "hand written")))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-add (list entry) '("alpha" . "refactor"))
      (should (equal '(("w1:p1" (herd . "refactor")))
                     herdr-herd-tests--reports))
      (should-not herdr-herd-tests--renames)
      (should-not herdr-herd-tests--agent-renames))))

(ert-deftest herdr-herd-leaving-clears-the-herd-and-id ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :label "hand written"
                                        :herd "refactor")))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-remove entry)
      (should (equal '(("w1:p1" (herd . "")))
                     herdr-herd-tests--reports))
      (should-not herdr-herd-tests--renames))))

;;;; Reading the herds

(ert-deftest herdr-herd-herds-come-from-the-tokens-panes-carry ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                      :session "s1" :pane "w1:p1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "b" :name "two"
                                      :session "s2" :pane "w2:p1"
                                      :herd "refactor"))
        (loose (herdr-herd-tests--entry "/tmp/dotfiles/" "c" :name "three"
                                        :session "s3" :pane "w3:p1")))
    (herdr-herd-tests--with-stubs (list one two loose)
      (should (equal '("refactor") (herdr-herd-names)))
      (should (equal '("one" "two")
                     (mapcar (lambda (entry) (alist-get 'name entry))
                             (herdr-herd-member-entries '("alpha" . "refactor")))))
      (should-not (herdr-herd-of-entry loose)))))

(ert-deftest herdr-herd-herds-come-out-in-name-order ()
  (let ((z (herdr-herd-tests--entry "/tmp/dotfiles/" "z" :name "z"
                                    :session "s1" :herd "zeta"))
        (a (herdr-herd-tests--entry "/tmp/projects/nmnm/" "a" :name "a"
                                    :session "s2" :herd "alpha")))
    (herdr-herd-tests--with-stubs (list z a)
      (should (equal '("alpha" "zeta") (herdr-herd-names))))))

(ert-deftest herdr-herd-a-closed-pane-leaves-the-herd-it-was-in ()
  (herdr-herd-tests--with-stubs nil
    (should-not (herdr-herd-names))
    (should-not (herdr-herd-member-entries '("alpha" . "refactor")))))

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

(ert-deftest herdr-herd-adding-renames-nobody-and-reports-only-the-herd ()
  (let ((named (herdr-herd-tests--entry "/tmp/projects/memex/" "index work"
                                        :name "chosen-by-hand" :session "s1"
                                        :pane "w1:p1"))
        (unnamed (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                          :session "s2" :pane "w2:p1")))
    (herdr-herd-tests--with-stubs (list named unnamed)
      (herdr-herd-add (list named unnamed) '("alpha" . "refactor"))
      (should-not herdr-herd-tests--agent-renames)
      (should-not herdr-herd-tests--renames)
      (should (equal '(("w1:p1" (herd . "refactor"))
                       ("w2:p1" (herd . "refactor")))
                     (sort (copy-sequence herdr-herd-tests--reports)
                           (lambda (a b) (string< (car a) (car b)))))))))

(ert-deftest herdr-herd-enlisting-reports-at-once-and-welcomes-once-ready ()
  (let* ((session (herdr-agent--make-session
                   :server "/tmp/alpha.sock" :kind "claude" :pane "w2:p1"
                   :project "/tmp/projects/nmnm/"))
         (old (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :session "s1" :pane "w1:p1"
                                       :herd "refactor"))
         (new (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :session "s2" :pane "w2:p1"
                                       :herd "refactor"))
         (agents (list old))
         (herdr-agent-ready-functions nil))
    (herdr-herd-tests--with-stubs agents
      (herdr-herd-enlist session '("alpha" . "refactor"))
      (should (equal '(("w2:p1" (herd . "refactor")))
                     herdr-herd-tests--reports))
      (should-not herdr-herd-tests--prompts)
      (setq agents (list old new))
      (run-hook-with-args 'herdr-agent-ready-functions 'another-session)
      (should-not herdr-herd-tests--prompts)
      (run-hook-with-args 'herdr-agent-ready-functions session)
      (should (string-match-p
               "you are nmnm in pane w2:p1"
               (cdr (assoc (herdr--entry-target new) herdr-herd-tests--prompts))))
      (should-not herdr-agent-ready-functions))))

(ert-deftest herdr-herd-adding-the-same-agent-twice-reports-nothing ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index work"
                                        :name "one" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-add (list entry) '("alpha" . "refactor"))
      (should-not herdr-herd-tests--reports))))

(ert-deftest herdr-herd-a-name-with-whitespace-never-reaches-herdr ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one")))
    (herdr-herd-tests--with-stubs (list entry)
      (should-error (herdr-herd-add (list entry) '("alpha" . "two words")) :type 'user-error)
      (should-not herdr-herd-tests--reports))))

(ert-deftest herdr-herd-joining-tells-the-joiner-the-roster-and-the-others-one-line ()
  (let ((old (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :session "s1" :pane "w1:p1"
                                      :herd "refactor"))
        (new (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :session "s2" :pane "w2:p1")))
    (herdr-herd-tests--with-stubs (list old new)
      (herdr-herd-add (list new) '("alpha" . "refactor"))
      (let ((to-old (cdr (assoc (herdr--entry-target old) herdr-herd-tests--prompts)))
            (to-new (cdr (assoc (herdr--entry-target new) herdr-herd-tests--prompts))))
        (should (equal 2 (length herdr-herd-tests--prompts)))
        (should (equal "[herd refactor] two (claude, w2:p1) joined."
                       to-old))
        (should (string-match-p "you are two" to-new))
        (should (string-match-p "herdr agent prompt" to-new))
        (should (string-match-p "^  w1:p1 +one " to-new))))))

(ert-deftest herdr-herd-the-roster-carries-what-protocol-functions-add ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                        :name "one" :herd "refactor"))
        (herdr-herd-protocol-functions
         (list (lambda (herd) (format "Extra about %s." (cdr herd)))
               #'ignore)))
    (herdr-herd-tests--with-stubs (list entry)
      (herdr-herd-announce '("alpha" . "refactor"))
      (should (string-match-p "\nExtra about refactor\\.\n"
                              (cdr (car herdr-herd-tests--prompts)))))))

(ert-deftest herdr-herd-leaving-tells-the-others-one-line ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :session "s1" :pane "w1:p1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :session "s2" :pane "w2:p1"
                                      :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one two)
      (herdr-herd-remove two)
      (should (equal (list (cons (herdr--entry-target one)
                                 "[herd refactor] two left."))
                     herdr-herd-tests--prompts)))))

(ert-deftest herdr-herd-announcing-tells-every-member-of-its-peers ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :session "s1" :pane "w1:p1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :session "s2" :pane "w2:p1"
                                      :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one two)
      (herdr-herd-announce '("alpha" . "refactor"))
      (let ((texts (mapcar #'cdr herdr-herd-tests--prompts)))
        (should (equal 2 (length texts)))
        (should (seq-find (lambda (text)
                            (and (string-match-p "you are one" text)
                                 (string-match-p "^  w2:p1 +two " text)))
                          texts))
        (should (seq-find (lambda (text)
                            (and (string-match-p "you are two" text)
                                 (string-match-p "^  w1:p1 +one " text)))
                          texts))))))

(ert-deftest herdr-herd-the-roster-tells-a-member-the-raw-cli-form ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one)
      (herdr-herd-announce '("alpha" . "refactor"))
      (let ((text (cdr (car herdr-herd-tests--prompts))))
        (should (string-match-p "herdr pane report-metadata" text))
        (should (string-match-p "herdr agent prompt" text))))))

(ert-deftest herdr-herd-announcing-skips-an-agent-mid-turn ()
  (let ((busy (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :session "s1" :pane "w1:p1"
                                       :status "working" :herd "refactor"))
        (idle (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :name "two" :session "s2" :pane "w2:p1"
                                       :herd "refactor")))
    (herdr-herd-tests--with-stubs (list busy idle)
      (herdr-herd-announce '("alpha" . "refactor"))
      (should (equal 1 (length herdr-herd-tests--prompts)))
      (should (string-match-p "you are two"
                              (cdr (car herdr-herd-tests--prompts)))))))

(ert-deftest herdr-herd-sending-tells-sent-functions-who-got-what ()
  (let ((idle (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :session "s1" :pane "w1:p1"
                                       :herd "refactor"))
        (busy (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :name "two" :session "s2" :pane "w2:p1"
                                       :status "working" :herd "refactor"))
        (seen nil))
    (herdr-herd-tests--with-stubs (list idle busy)
      (let ((herdr-herd-sent-functions
             (list (lambda (entry text)
                     (push (cons (alist-get 'name entry) text) seen)))))
        (herdr-herd-broadcast '("alpha" . "refactor") "ping"))
      (should (equal seen '(("one" . "ping")))))))

(ert-deftest herdr-herd-broadcast-reaches-only-the-idle-members ()
  (let ((idle (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                       :name "one" :session "s1" :pane "w1:p1"
                                       :herd "refactor"))
        (busy (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                       :name "two" :session "s2" :pane "w2:p1"
                                       :status "blocked" :herd "refactor")))
    (herdr-herd-tests--with-stubs (list idle busy)
      (herdr-herd-broadcast '("alpha" . "refactor") "ping")
      (should (equal '("ping") (mapcar #'cdr herdr-herd-tests--prompts))))))

;;;; Dissolving

(ert-deftest herdr-herd-dissolving-clears-every-member-s-tokens ()
  (let ((one (herdr-herd-tests--entry "/tmp/projects/memex/" "index"
                                      :name "one" :session "s1" :pane "w1:p1"
                                      :herd "refactor"))
        (two (herdr-herd-tests--entry "/tmp/projects/nmnm/" "nmnm"
                                      :name "two" :session "s2" :pane "w2:p1"
                                      :herd "refactor")))
    (herdr-herd-tests--with-stubs (list one two)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
        (herdr-herd-dissolve '("alpha" . "refactor")))
      (should (equal '(("w1:p1" (herd . ""))
                       ("w2:p1" (herd . "")))
                     (sort herdr-herd-tests--reports
                           (lambda (a b) (string< (car a) (car b))))))
      (should-not herdr-herd-tests--renames))))


;;;; The session a herd lives on

(ert-deftest herdr-herd-a-herd-is-named-by-its-session-and-its-name ()
  (should (equal "refactor" (herdr-herd-label '(shared . "refactor"))))
  (should (equal "cmw/refactor" (herdr-herd-label '("cmw" . "refactor"))))
  (should (herdr-herd--same-p '(nil . "a") '(shared . "a")))
  (should-not (herdr-herd--same-p '("cmw" . "a") '("gf" . "a")))
  (should-not (herdr-herd--same-p '("cmw" . "a") '("cmw" . "b"))))

(ert-deftest herdr-herd-alike-labels-on-two-sessions-are-two-herds ()
  "`herdr agent prompt' reaches one server, so a member on another session
could neither be reached nor reach back."
  (let ((here (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                       :session "s1" :herd "refactor"))
        (there (herdr-herd-tests--entry "/tmp/projects/nmnm/" "b" :name "two"
                                        :session "s2" :herd "refactor"
                                        :on "beta")))
    (herdr-herd-tests--with-stubs (list here there)
      (should (equal 2 (length (herdr-herds))))
      (should (equal '("one")
                     (mapcar (lambda (entry) (alist-get 'name entry))
                             (herdr-herd-member-entries '("alpha" . "refactor")))))
      (should (equal '("two")
                     (mapcar (lambda (entry) (alist-get 'name entry))
                             (herdr-herd-member-entries '("beta" . "refactor"))))))))

(ert-deftest herdr-herd-names-are-those-of-one-session ()
  (let ((here (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                       :session "s1" :herd "here"))
        (there (herdr-herd-tests--entry "/tmp/projects/nmnm/" "b" :name "two"
                                        :session "s2" :herd "there"
                                        :on "beta")))
    (herdr-herd-tests--with-stubs (list here there)
      (should (equal '("here") (herdr-herd-names "alpha")))
      (should (equal '("there") (herdr-herd-names "beta")))
      (should (equal '("here" "there") (sort (herdr-herd-names) #'string<))))))

(ert-deftest herdr-herd-adding-an-agent-of-another-session-is-refused ()
  (let ((here (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                       :session "s1" :pane "w1:p1"))
        (there (herdr-herd-tests--entry "/tmp/projects/nmnm/" "b" :name "two"
                                        :session "s2" :pane "w2:p1"
                                        :on "beta")))
    (herdr-herd-tests--with-stubs (list here there)
      (herdr-herd-add (list here there) '("alpha" . "refactor"))
      (should (equal '("w1:p1") (mapcar #'car herdr-herd-tests--reports))))))

(ert-deftest herdr-herd-live-agents-narrow-to-one-session ()
  (let ((here (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                       :session "s1"))
        (there (herdr-herd-tests--entry "/tmp/projects/nmnm/" "b" :name "two"
                                        :session "s2" :on "beta")))
    (herdr-herd-tests--with-stubs (list here there)
      (should (equal '("one")
                     (mapcar (lambda (entry) (alist-get 'name entry))
                             (herdr-herd-live-agents "alpha"))))
      (should (equal 2 (length (herdr-herd-live-agents)))))))

(ert-deftest herdr-herd-the-session-comes-from-point-where-point-names-one ()
  (let ((entry (herdr-herd-tests--entry "/tmp/projects/memex/" "a" :name "one"
                                        :herd "refactor")))
    (cl-letf (((symbol-function 'herdr-herd--section-value)
               (lambda (type)
                 (when (eq type 'herdr-status-agent) entry)))
              ((symbol-function 'herdr-read-session)
               (lambda (&rest _) (error "asked for a session it already knew"))))
      (should (equal "alpha" (herdr-herd-session-at-point)))
      (should (equal '("alpha" . "refactor") (herdr-herd-at-point))))))

(ert-deftest herdr-herd-the-session-is-asked-for-where-point-names-none ()
  "Off an agent, a herd and a session there is nothing to take the session
from, and a herd on the wrong server can reach nobody."
  (let (asked)
    (cl-letf (((symbol-function 'herdr-herd--section-value) (lambda (_) nil))
              ((symbol-function 'herdr-read-session)
               (lambda (&rest _) (setq asked t) "cmw")))
      (should (eq 'unknown (herdr-herd-session-at-point)))
      (should (equal "cmw" (herdr-herd--read-session)))
      (should asked))))

(ert-deftest herdr-herd-a-session-row-names-its-own-session ()
  (cl-letf (((symbol-function 'herdr-herd--section-value)
             (lambda (type)
               (when (eq type 'herdr-status-session) "/tmp/cmw.sock")))
            ((symbol-function 'herdr-all-sessions) (lambda () '(shared "cmw")))
            ((symbol-function 'herdr-server-key)
             (lambda () (if (equal herdr-session "cmw")
                            "/tmp/cmw.sock"
                          "/tmp/shared.sock"))))
    (should (equal "cmw" (herdr-herd-session-at-point)))))

(ert-deftest herdr-herd-asynchronous-calls-take-the-synchronous-arguments-and-two-continuations ()
  (should (equal (and (fboundp 'herdr-herd-live-agents-async)
                      (func-arity 'herdr-herd-live-agents-async))
                 '(1 . 3)))
  (should (equal (mapcar (lambda (name)
                           (cons name (and (fboundp name) (cdr (func-arity name)))))
                         '(herdr-agent-list-async
                           herdr-agent-rename-async
                           herdr-agent--available-name-async
                           herdr-agent--repository-async))
                 '((herdr-agent-list-async . 3)
                   (herdr-agent-rename-async . 4)
                   (herdr-agent--available-name-async . 4)
                   (herdr-agent--repository-async . 3)))))

;;;; Reading the live agents without waiting

(defvar herdr-herd-tests--waits nil
  "Names of the primitives that wait on another process, newest first.")

(defvar herdr-herd-tests--requests nil
  "Each `herdr-request-async' call as (SOCKET METHOD PARAMS CALLBACK ERRBACK).
Newest first; a test settles one by calling its CALLBACK or ERRBACK.")

(defvar herdr-herd-tests--session-lists nil
  "Each `herdr session' run as (ARGS CALLBACK ERRBACK), newest first.")

(defvar herdr-herd-tests--kept-names nil
  "Entries `herdr-agent-keep-names' was called with, newest first.")

(defmacro herdr-herd-tests--with-async-servers (&rest body)
  "Run BODY with herdr and its CLI reached only through captured continuations.
The shared session is configured, the state file holds no assignment,
and a primitive that waits on another process records its name in
`herdr-herd-tests--waits' before failing as an unreachable herdr does."
  (declare (indent 0) (debug (body)))
  `(let* ((config (make-temp-file "herdr-herd-tests" t))
          (process-environment (cons (concat "XDG_CONFIG_HOME=" config)
                                     process-environment))
          (herdr-session 'shared)
          (herdr-socket-path nil)
          (herdr-session-alist nil)
          (herdr-project-sessions nil)
          (herdr-state-file (expand-file-name "absent.eld" config))
          (herdr--stored-assignments nil)
          (herdr-session-functions '(herdr-agent-sessions))
          (herdr-herd-tests--waits nil)
          (herdr-herd-tests--requests nil)
          (herdr-herd-tests--session-lists nil)
          (herdr-herd-tests--kept-names nil)
          (native-comp-enable-subr-trampolines nil))
     (unwind-protect
         (cl-letf (((symbol-function 'herdr-request-async)
                    (lambda (method params callback &optional errback _timeout)
                      (push (list (herdr-socket-file) method params callback errback)
                            herdr-herd-tests--requests)
                      t))
                   ((symbol-function 'herdr--session-cli-async)
                    (lambda (args callback errback)
                      (push (list args callback errback)
                            herdr-herd-tests--session-lists)))
                   ((symbol-function 'herdr-agent-keep-names)
                    (lambda (entries)
                      (push entries herdr-herd-tests--kept-names)
                      entries))
                   ((symbol-function 'herdr--send-request)
                    (lambda (&rest _)
                      (push 'herdr--send-request herdr-herd-tests--waits)
                      (signal 'herdr-error (list "no herdr socket"))))
                   ((symbol-function 'herdr--read-line)
                    (lambda (&rest _) (push 'herdr--read-line herdr-herd-tests--waits) nil))
                   ((symbol-function 'herdr--await)
                    (lambda (&rest _) (push 'herdr--await herdr-herd-tests--waits) nil))
                   ((symbol-function 'call-process)
                    (lambda (&rest _) (push 'call-process herdr-herd-tests--waits) 1))
                   ((symbol-function 'process-file)
                    (lambda (&rest _) (push 'process-file herdr-herd-tests--waits) 1))
                   ((symbol-function 'process-lines)
                    (lambda (&rest _) (push 'process-lines herdr-herd-tests--waits) nil))
                   ((symbol-function 'accept-process-output)
                    (lambda (&rest _)
                      (push 'accept-process-output herdr-herd-tests--waits)
                      nil)))
           ,@body)
       (delete-directory config t))))

(defun herdr-herd-tests--running (&rest names)
  "Answer the captured `herdr session list' with NAMES running beside default."
  (let ((run (seq-find (lambda (run) (equal (car run) '("list")))
                       herdr-herd-tests--session-lists)))
    (should run)
    (funcall (nth 1 run)
             `((sessions ((name . "default") (running . t))
                         ,@(mapcar (lambda (name) `((name . ,name) (running . t)))
                                   names))))))

(defun herdr-herd-tests--requests-to (session method)
  "Return the captured requests of METHOD to SESSION's socket, newest first."
  (let ((socket (herdr-session-socket session)))
    (seq-filter (lambda (request)
                  (and (equal (nth 0 request) socket) (equal (nth 1 request) method)))
                herdr-herd-tests--requests)))

(defun herdr-herd-tests--answer (session method result)
  "Answer SESSION's newest captured METHOD request with RESULT."
  (let ((request (car (herdr-herd-tests--requests-to session method))))
    (should request)
    (funcall (nth 3 request) result)))

(defun herdr-herd-tests--time-out (session method)
  "Fail SESSION's newest captured METHOD request as a silent herdr does."
  (let ((request (car (herdr-herd-tests--requests-to session method))))
    (should request)
    (funcall (nth 4 request) '(herdr-error "Timed out waiting for herdr response"))))

(defun herdr-herd-tests--pinged-p ()
  "Return non-nil when any server was sent a ping."
  (seq-some (lambda (request) (equal (nth 1 request) "ping"))
            herdr-herd-tests--requests))

(defun herdr-herd-tests--brief (entries)
  "Return ENTRIES as (NAME PANE-LABEL SESSION) lists."
  (mapcar (lambda (entry)
            (list (alist-get 'name entry)
                  (alist-get 'pane_label entry)
                  (alist-get 'session entry)))
          entries))

(defconst herdr-herd-tests--shared-panes
  '((panes ((pane_id . "w1:p1") (label . "reviewer"))
           ((pane_id . "w1:p2"))))
  "What the shared server answers `pane.list' with.")

(defconst herdr-herd-tests--shared-agents
  '((agents ((pane_id . "w1:p1") (terminal_id . "t1") (agent . "claude")
             (name . "one")
             (agent_session (agent . "claude") (kind . "id") (value . "s1")))
            ((pane_id . "w1:p2") (terminal_id . "t2") (agent . "shell")
             (name . "bare"))))
  "What the shared server answers `agent.list' with.
Only the first agent has an agent session, so only it is live.")

(defun herdr-herd-tests--answer-shared ()
  "Settle every read the shared server is asked for its agents."
  (herdr-herd-tests--answer 'shared "pane.list" herdr-herd-tests--shared-panes)
  (herdr-herd-tests--answer 'shared "agent.list" herdr-herd-tests--shared-agents))

(ert-deftest herdr-herd-live-agents-async-answers-with-the-sessions-that-answered ()
  "A silent session is skipped once its reads fail, and no server is pinged."
  (herdr-herd-tests--with-async-servers
    (let (results errors)
      (herdr-herd-live-agents-async (lambda (entries) (push entries results))
                                    (lambda (error) (push error errors)))
      (should-not results)
      (herdr-herd-tests--running "beta")
      (herdr-herd-tests--answer-shared)
      (should-not results)
      (herdr-herd-tests--time-out "beta" "pane.list")
      (should (= 1 (length results)))
      (should (equal '(("one" "reviewer" shared))
                     (herdr-herd-tests--brief (car results))))
      (should (equal (herdr-session-server-key 'shared)
                     (alist-get 'server_key (car (car results)))))
      (should-not errors)
      (should (= 1 (length (herdr-herd-tests--requests-to "beta" "pane.list"))))
      (should-not (herdr-herd-tests--pinged-p))
      (should-not herdr-herd-tests--kept-names)
      (should-not herdr-herd-tests--waits))))

(ert-deftest herdr-herd-live-agents-async-reads-past-the-dashboard-in-the-current-buffer ()
  "Callbacks run with the dashboard current still read every session."
  (herdr-herd-tests--with-async-servers
    (let ((dashboard (generate-new-buffer "*herdr-status*"))
          (dashboard-read nil)
          results errors)
      (unwind-protect
          (with-current-buffer dashboard
            (setq-local herdr-entries-in-scope-function
                        (lambda ()
                          (setq dashboard-read t)
                          (list (herdr-herd-tests--entry
                                 "/tmp/projects/memex/" "a" :name "on-screen"))))
            (herdr-herd-live-agents-async (lambda (entries) (push entries results))
                                          (lambda (error) (push error errors)))
            (herdr-herd-tests--running "beta")
            (herdr-herd-tests--answer-shared)
            (herdr-herd-tests--time-out "beta" "pane.list")
            (should (eq dashboard (current-buffer)))
            (should (equal '((("one" "reviewer" shared)))
                           (mapcar #'herdr-herd-tests--brief results)))
            (should-not errors)
            (should-not dashboard-read)
            (should-not (herdr-herd-tests--pinged-p))
            (should-not herdr-herd-tests--waits))
        (kill-buffer dashboard)))))

(ert-deftest herdr-herd-live-agents-async-keeps-the-synchronous-order ()
  "Entries come in session order however the sessions settle."
  (herdr-herd-tests--with-async-servers
    (let (results errors)
      (herdr-herd-live-agents-async (lambda (entries) (push entries results))
                                    (lambda (error) (push error errors)))
      (herdr-herd-tests--running "beta")
      (herdr-herd-tests--answer "beta" "pane.list" '((panes ((pane_id . "w2:p1")))))
      (herdr-herd-tests--answer
       "beta" "agent.list"
       '((agents ((pane_id . "w2:p1") (terminal_id . "t9") (agent . "codex")
                  (name . "two")
                  (agent_session (agent . "codex") (kind . "id") (value . "s2"))))))
      (should-not results)
      (herdr-herd-tests--answer-shared)
      (should (equal '((("one" "reviewer" shared) ("two" nil "beta")))
                     (mapcar #'herdr-herd-tests--brief results)))
      (should-not errors)
      (should-not herdr-herd-tests--waits))))

(ert-deftest herdr-herd-live-agents-async-fails-only-when-no-session-answered ()
  (herdr-herd-tests--with-async-servers
    (let (results errors)
      (herdr-herd-live-agents-async (lambda (entries) (push entries results))
                                    (lambda (error) (push error errors)))
      (herdr-herd-tests--running "beta")
      (herdr-herd-tests--time-out 'shared "pane.list")
      (should-not errors)
      (herdr-herd-tests--time-out "beta" "pane.list")
      (should-not results)
      (should (= 1 (length errors)))
      (should (memq 'herdr-error (get (car (car errors)) 'error-conditions)))
      (should-not (herdr-herd-tests--pinged-p))
      (should-not herdr-herd-tests--waits))))

(provide 'herdr-herd-tests)
;;; herdr-herd-tests.el ends here
