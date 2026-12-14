;;; herdr-tests.el --- Tests for herdr.el -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with:
;;   emacs -Q --batch -L . -l herdr-tests.el -f ert-run-tests-batch-and-exit
;;
;; The socket tests run against a fake server, so no herdr install is needed.
;; Tests that need a real server skip themselves when none answers.

;;; Code:

(require 'ert)
(require 'herdr)
(require 'herdr-api)
(require 'herdr-agent)

(setq herdr-agent-names-file (make-temp-file "herdr-agent-names" nil ".eld"))

(defvar herdr-tests--socket-dir nil)
(defvar ghostel-mode-hook)
(defvar ghostel-exit-functions)
(defvar ghostel--term)
(defvar ghostel-ignore-cursor-change)

(defun herdr-tests--start-server (handler)
  "Start a fake herdr API server answering with HANDLER.
HANDLER receives the decoded request alist and returns the response
alist.  Returns the socket path."
  (setq herdr-tests--socket-dir (make-temp-file "herdr-test" t))
  (advice-add 'herdr--await :override #'herdr-tests--await)
  (let ((path (expand-file-name "herdr.sock" herdr-tests--socket-dir)))
    (make-network-process
     :name "herdr-test-server" :server t :family 'local :service path
     :coding 'utf-8-unix :noquery t
     :filter (lambda (proc chunk)
               (let ((request (json-parse-string
                               (string-trim-right chunk)
                               :object-type 'alist :array-type 'list
                               :null-object :null :false-object :false)))
                 (process-send-string
                  proc (concat (json-serialize (funcall handler request)) "\n")))))
    path))

(defun herdr-tests--await (_proc)
  "Wait for any output, so the fake server in this Emacs can answer."
  (accept-process-output nil 0.05))

(defun herdr-tests--teardown ()
  "Stop fake servers and remove their socket directory."
  (advice-remove 'herdr--await #'herdr-tests--await)
  (dolist (proc (process-list))
    (when (string-prefix-p "herdr-test-server" (process-name proc))
      (delete-process proc)))
  (when (and herdr-tests--socket-dir (file-directory-p herdr-tests--socket-dir))
    (delete-directory herdr-tests--socket-dir t))
  (setq herdr-tests--socket-dir nil))

(ert-deftest herdr-socket-file-defaults-to-the-default-core ()
  (let ((process-environment (append '("XDG_STATE_HOME=/xdg" "HC_SOCKET")
                                     process-environment))
        (herdr-socket-path nil))
    (should (equal (herdr-socket-file) "/xdg/herdr-core/default/default.sock"))
    (let ((process-environment (cons "HC_SOCKET=/tmp/hc.sock" process-environment)))
      (should (equal (herdr-socket-file) "/tmp/hc.sock"))
      (let ((herdr-socket-path "/tmp/other.sock"))
        (should (equal (herdr-socket-file) "/tmp/other.sock"))))))

(ert-deftest herdr-attach-command-shape ()
  (let ((herdr-executable "hc")
        (herdr-attach-history 500))
    (should (equal (herdr-attach-command "t7")
                   '("hc" "attach" "--history" "500" "t7")))
    (should (equal (herdr-attach-command "t7" t)
                   '("hc" "attach" "--history" "500" "--observe" "t7")))))

(defun herdr-tests--api-buffers ()
  (seq-count (lambda (buffer) (string-prefix-p " *herdr-api*" (buffer-name buffer)))
             (buffer-list)))

(ert-deftest herdr-request-to-a-refusing-socket-leaves-no-buffer ()
  (let* ((directory (make-temp-file "herdr-test" t))
         (herdr-socket-path (expand-file-name "herdr.sock" directory))
         (before (herdr-tests--api-buffers)))
    (unwind-protect
        (progn
          (write-region "" nil herdr-socket-path)
          (should-error (herdr-request "ping") :type 'herdr-error)
          (should (= (herdr-tests--api-buffers) before)))
      (delete-directory directory t))))

(ert-deftest herdr-subscription-buffer-dies-with-its-process ()
  (unwind-protect
      (let* ((herdr-socket-path (herdr-tests--start-server (lambda (_) '((result)))))
             (before (herdr-tests--api-buffers))
             (proc (herdr-subscribe #'ignore)))
        (should (= (herdr-tests--api-buffers) (1+ before)))
        (delete-process proc)
        (should (= (herdr-tests--api-buffers) before)))
    (herdr-tests--teardown)))

(ert-deftest herdr-request-returns-result ()
  (unwind-protect
      (let* ((requests nil)
             (herdr-socket-path
              (herdr-tests--start-server
               (lambda (request)
                 (push request requests)
                 `((id . ,(alist-get 'id request))
                   (result . ((type . "pong") (protocol . 17))))))))
        (should (equal (alist-get 'protocol (herdr-request "ping")) 17))
        (should (equal (alist-get 'method (car requests)) "ping"))
        (should (herdr-available-p)))
    (herdr-tests--teardown)))

(ert-deftest herdr-request-sends-params ()
  (unwind-protect
      (let* ((requests nil)
             (herdr-socket-path
              (herdr-tests--start-server
               (lambda (request)
                 (push request requests)
                 `((id . ,(alist-get 'id request))
                   (result . ((ok . t))))))))
        (herdr-request "terminal.send" '((terminal . "t1") (text . "hi")))
        (require 'herdr-agent)
        (herdr-agent-stop "t7")
        (setq requests (nreverse requests))
        (should (equal (mapcar (lambda (request) (alist-get 'method request)) requests)
                       '("terminal.send" "terminal.kill" "terminal.rm")))
        (should (equal (alist-get 'params (nth 0 requests))
                       '((terminal . "t1") (text . "hi"))))
        (should (equal (alist-get 'terminal (alist-get 'params (nth 1 requests))) "t7"))
        (should (equal (alist-get 'terminal (alist-get 'params (nth 2 requests))) "t7")))
    (herdr-tests--teardown)))

(ert-deftest herdr-request-signals-api-errors ()
  (unwind-protect
      (let ((herdr-socket-path
             (herdr-tests--start-server
              (lambda (request)
                `((id . ,(alist-get 'id request))
                  (error . ((code . "agent_not_found") (message . "nope"))))))))
        (let ((err (should-error (herdr-request "agent.get" '((target . "x")))
                                 :type 'herdr-api-error)))
          (should (equal (cadr err) "agent_not_found"))))
    (herdr-tests--teardown)))

(ert-deftest herdr-request-without-socket-signals ()
  (let ((herdr-socket-path "/nonexistent/herdr.sock"))
    (should-error (herdr-request "ping") :type 'herdr-error)
    (should-not (herdr-available-p))))

(defun herdr-tests--server-send (&rest messages)
  "Send MESSAGES from the fake server to every connected client."
  (dolist (proc (process-list))
    (when (and (string-prefix-p "herdr-test-server" (process-name proc))
               (process-contact proc :remote))
      (dolist (message messages)
        (process-send-string proc (concat (json-serialize message) "\n")))))
  (accept-process-output nil 0.05))

(defun herdr-tests--event (seq type terminal data)
  "Return the notification of event TYPE number SEQ about TERMINAL with DATA."
  `((jsonrpc . "2.0") (method . "event")
    (params . ((seq . ,seq) (type . ,type) (terminal . ,terminal) (data . ,data)))))

(ert-deftest herdr-subscribe-applies-each-event-to-the-terminal-record ()
  (unwind-protect
      (let* ((t1 '((address . "t1") (state . "live") (pid . 7)
                   (labels . ((ws . "a")))))
             (t2 '((address . "t2") (state . "live") (labels . ((ws . "a")))))
             (requests nil)
             (received nil)
             (herdr-socket-path
              (herdr-tests--start-server
               (lambda (request)
                 (push request requests)
                 `((id . ,(alist-get 'id request))
                   (result . ((seq . 1) (terminals . [,t1]))))))))
        (herdr-subscribe (lambda (type record _data)
                           (push (list type (alist-get 'address record)
                                       (alist-get 'state record)
                                       (alist-get 'x (alist-get 'labels record)))
                                 received))
                         nil '((labels . ((ws . "a")))))
        (accept-process-output nil 0.05)
        (herdr-tests--server-send
         '((jsonrpc . "2.0") (method . "heartbeat") (params . ((seq . 1))))
         (herdr-tests--event 2 "labels" "t1" '((labels . ((ws . "a") (x . "1")))))
         (herdr-tests--event 2 "labels" "t1" '((labels . ((ws . "a") (x . "2")))))
         (herdr-tests--event 3 "finished" "t1"
                             '((reason . "killed") (exit_code . :null) (signal . 9)
                               (finished_ms . 5)))
         (herdr-tests--event 4 "created" "t2" t2)
         `((jsonrpc . "2.0") (method . "missed")
           (params . ((seq . 10) (terminals . [,t2]))))
         (herdr-tests--event 9 "removed" "t2" nil))
        (should (equal (alist-get 'params (car requests)) '((labels . ((ws . "a"))))))
        (should (equal (nreverse received)
                       '(("snapshot" "t1" "live" nil)
                         ("labels" "t1" "live" "1")
                         ("finished" "t1" "finished" "1")
                         ("created" "t2" "live" nil)
                         ("snapshot" "t2" "live" nil)
                         ("removed" "t1" "finished" "1")))))
    (herdr-tests--teardown)))

(ert-deftest herdr-subscribe-reports-a-subscription-the-server-ends ()
  (unwind-protect
      (let* ((herdr-socket-path (herdr-tests--start-server (lambda (_) '((result)))))
             (closed 0)
             (ended (herdr-subscribe #'ignore (lambda () (cl-incf closed))))
             (deleted (herdr-subscribe #'ignore (lambda () (cl-incf closed)))))
        (accept-process-output nil 0.05)
        (delete-process deleted)
        (should (= closed 0))
        (dolist (proc (process-list))
          (when (and (string-prefix-p "herdr-test-server" (process-name proc))
                     (process-contact proc :remote))
            (delete-process proc)))
        (while (process-live-p ended)
          (accept-process-output nil 0.05))
        (accept-process-output nil 0.05)
        (should (= closed 1)))
    (herdr-tests--teardown)))

(ert-deftest herdr-default-buffer-name-names-terminal-worktree-and-branch ()
  (let* ((root (make-temp-file "herdr-name" t))
         (repo (expand-file-name "app" root))
         (worktree (expand-file-name "app-wt" root)))
    (make-directory repo)
    (unwind-protect
        (let ((default-directory repo))
          (should (equal (herdr-default-buffer-name "zsh" nil "t7") "*herdr terminal: t7*"))
          (should (equal (herdr-default-buffer-name "claude" root "t7" "claude")
                         "*herdr agent: t7*"))
          (should (zerop (call-process "git" nil nil nil "init" "-q" "-b" "topic/x")))
          (should (equal (herdr-directory-branch repo) "topic/x"))
          (should (equal (herdr-default-buffer-name "claude" (file-name-as-directory repo)
                                                    "t7" "claude")
                         "*herdr agent: t7 app topic/x*"))
          (should (zerop (call-process "git" nil nil nil "-c" "user.name=t"
                                       "-c" "user.email=t@t" "commit" "-q"
                                       "--allow-empty" "-m" "init")))
          (should (zerop (call-process "git" nil nil nil "worktree" "add" "-q"
                                       "-b" "feat/y" worktree)))
          (should (equal (herdr-default-buffer-name "claude" worktree "t7" "claude")
                         "*herdr agent: t7 app-wt feat/y*"))
          (let ((herdr-buffer-name-format "*herdr %k: %r %l*"))
            (should (equal (herdr-default-buffer-name "claude" worktree "t7" "claude")
                           "*herdr agent: app claude*")))
          (should (equal (herdr-directory-branch (expand-file-name "src" worktree))
                         nil))
          (make-directory (expand-file-name "src" worktree))
          (should (equal (herdr-directory-branch (expand-file-name "src" worktree))
                         "feat/y"))
          (should (zerop (call-process "git" nil nil nil "checkout" "-q" "--detach")))
          (let ((detached (herdr-directory-branch repo)))
            (should (string-match-p "\\`[0-9a-f]\\{7\\}\\'" detached))
            (should (equal detached
                           (herdr--git-line repo "rev-parse" "--short=7" "HEAD"))))
          (should-not (herdr-directory-branch root)))
      (delete-directory root t))))

(ert-deftest herdr-entry-label-shows-an-agent-name-by-its-title ()
  (require 'herdr-agent)
  (let ((herdr-agent-title-function #'upcase))
    (should (equal (herdr--entry-label '((name . "api-review") (label . "x")))
                   "API-REVIEW"))
    (should (equal (herdr--entry-label
                    '((name . "api-review-v2") (tokens . ((title . "API Review: v2")))))
                   "API Review: v2"))
    (should (equal (herdr--entry-label
                    '((name . "renamed") (tokens . ((title . "API Review: v2")))))
                   "RENAMED"))
    (should (equal (herdr--entry-label '((label . "x"))) "x"))
    (should (equal (herdr--entry-label
                    '((agent . "claude")
                      (terminal_title_stripped . "task-keyed-approach")))
                   "TASK-KEYED-APPROACH"))
    (should (equal (herdr--entry-label
                    '((agent . "claude")
                      (terminal_title_stripped . "Section spacing")))
                   "Section spacing"))
    (should (equal (herdr--entry-label '((terminal_title_stripped . "zsh")))
                   "zsh"))))

(ert-deftest herdr-buffer-names-make-room-for-repeated-labels ()
  (let ((herdr-buffer-name-function (lambda (label &rest _) (format "*herdr: %s*" label)))
        (first (get-buffer-create "*herdr: 1*"))
        (second nil))
    (unwind-protect
        (progn
          (start-process "herdr-test-sleep" first "sleep" "30")
          (herdr-claim-buffer first "term_a")
          (should (equal (herdr--free-buffer-name "1" "term_b") "*herdr: 1<2>*"))
          (should-error (herdr--free-buffer-name "1" "term_a") :type 'user-error)
          (setq second (get-buffer-create "*herdr: 1<2>*"))
          (start-process "herdr-test-sleep-2" second "sleep" "30")
          (herdr-claim-buffer second "term_b")
          (should (equal (herdr--free-buffer-name "1" "term_c") "*herdr: 1<3>*")))
      (dolist (buffer (list first second))
        (when (buffer-live-p buffer)
          (when-let* ((process (get-buffer-process buffer))) (delete-process process))
          (kill-buffer buffer))))))

(ert-deftest herdr-entry-directory-follows-the-running-process ()
  (should (equal (herdr-entry-directory
                  '((cwd . "/src/app") (foreground_cwd . "/src/app/.worktrees/x")))
                 "/src/app/.worktrees/x"))
  (should (equal (herdr-entry-directory '((cwd . "/src/app"))) "/src/app"))
  (should (equal (herdr-entry-directory
                  '((cwd . "/src/app") (foreground_cwd . "")))
                 "/src/app"))
  (should-not (herdr-entry-directory '((pane_id . "%1")))))

(ert-deftest herdr-attach-keeps-a-buffer-out-of-a-directory-that-is-gone ()
  (let* ((root (file-truename (make-temp-file "herdr-live-directory" t)))
         (gone (expand-file-name "removed" root))
         (buffers nil)
         (messages nil))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr--terminal-exec)
                   (lambda (buffer _program _arguments) buffer))
                  ((symbol-function 'herdr-attach-command)
                   (lambda (&rest _) '("herdr" "attach")))
                  ((symbol-function 'message)
                   (lambda (format &rest arguments)
                     (push (apply #'format format arguments) messages))))
          (should (equal (herdr-live-directory root) (file-name-as-directory root)))
          (should-not (herdr-live-directory gone))
          (should-not (herdr-live-directory ""))
          (should-not (herdr-live-directory nil))
          (let ((default-directory (file-name-as-directory root)))
            (push (herdr-attach-terminal "term_live" :label "live" :directory root)
                  buffers)
            (should (equal (buffer-local-value 'default-directory (car buffers))
                           (file-name-as-directory root)))
            (should-not messages)
            (push (herdr-attach-terminal "term_gone" :label "gone" :directory gone)
                  buffers)
            (should (equal (buffer-local-value 'default-directory (car buffers))
                           (file-name-as-directory root)))
            (should (equal (length messages) 1))
            (should (string-match-p "which is gone" (car messages)))))
      (dolist (buffer buffers)
        (when (buffer-live-p buffer) (kill-buffer buffer)))
      (delete-directory root t))))

(ert-deftest herdr-repository-root-folds-a-worktree-into-its-checkout ()
  (unless (executable-find "git")
    (ert-skip "git is not installed"))
  (let* ((root (file-truename (make-temp-file "herdr-repository" t)))
         (main (expand-file-name "main" root))
         (worktree (expand-file-name "side" root))
         (herdr--repository-roots (make-hash-table :test #'equal)))
    (unwind-protect
        (progn
          (make-directory main)
          (let ((default-directory (file-name-as-directory main)))
            (should (eq 0 (call-process "git" nil nil nil "init" "--quiet")))
            (call-process "git" nil nil nil "config" "user.email" "t@example.com")
            (call-process "git" nil nil nil "config" "user.name" "Herdr Test")
            (with-temp-file (expand-file-name "a" main) (insert "a\n"))
            (call-process "git" nil nil nil "add" "a")
            (call-process "git" nil nil nil "commit" "--quiet" "-m" "one")
            (should (eq 0 (call-process "git" nil nil nil "worktree" "add"
                                        "--quiet" "-b" "side" worktree))))
          (should (equal (herdr-repository-root main) main))
          (should (equal (herdr-repository-root worktree) main))
          (should (equal (herdr-directory-project worktree) "main"))
          (should-not (herdr-repository-root root))
          (should-not (herdr-repository-root (expand-file-name "gone" root)))
          (should (= (hash-table-count herdr--repository-roots) 3)))
      (delete-directory root t))))

(ert-deftest herdr-recent-first-leads-with-what-was-reached-for ()
  (let* ((one '((server_key . "/s") (terminal_id . "t1") (name . "one")))
         (two '((server_key . "/s") (terminal_id . "t2") (name . "two")))
         (three '((server_key . "/s") (terminal_id . "t3") (name . "three")))
         (entries (list one two three))
         (herdr--recent-session-targets nil))
    (should (equal (herdr-recent-first entries) entries))
    (setq herdr--recent-session-targets
          '(("/s" . "t3") ("/s" . "gone") ("/s" . "t1")))
    (should (equal (mapcar (lambda (entry) (alist-get 'name entry))
                           (herdr-recent-first entries))
                   '("three" "one" "two")))
    (should-not (herdr-recent-first nil))))

(ert-deftest herdr-read-entry-keeps-the-order-it-was-handed ()
  (let ((entries (list '((name . "zeta") (terminal_id . "t1") (server_key . "/s"))
                       '((name . "alpha") (terminal_id . "t2") (server_key . "/s"))))
        metadata)
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt table &rest _)
                 (setq metadata (cdr (funcall table "" nil 'metadata)))
                 "zeta")))
      (herdr-read-entry "Pick: " entries))
    (should (eq (alist-get 'display-sort-function metadata) #'identity))
    (should (eq (alist-get 'cycle-sort-function metadata) #'identity))))

(ert-deftest herdr-attach-plain-terminal-offers-only-terminals-running-no-agent ()
  (let (offered)
    (cl-letf (((symbol-function 'herdr-terminals)
               (lambda ()
                 '(((address . "t1") (status . ((app . "claude"))))
                   ((address . "t9") (argv . ("zsh")) (labels . ((ws . "app")))))))
              ((symbol-function 'herdr-read-entry)
               (lambda (_prompt entries &rest _)
                 (setq offered entries)
                 (car entries)))
              ((symbol-function 'herdr-attach-entry) #'identity))
      (call-interactively #'herdr-attach-plain-terminal))
    (should (equal (mapcar (lambda (entry) (alist-get 'terminal_id entry)) offered)
                   '("t9")))
    (should-not (alist-get 'agent (car offered)))
    (should (equal (alist-get 'workspace_id (car offered)) "app"))))

(ert-deftest herdr-terminal-entry-reads-its-agent-session-from-session-labels ()
  (let ((entry (herdr--terminal-entry
                '((address . "t1w") (status . ((app . "claude")))
                  (labels . ((ws . "tropos")
                             (session.id . "abc-123")
                             (session.path . "/tmp/x.jsonl")
                             (session.source . "resume")))))))
    (should (equal (alist-get 'agent_session entry)
                   '((source . "herdr:claude") (agent . "claude") (kind . "id")
                     (value . "abc-123") (path . "/tmp/x.jsonl")
                     (start . "resume"))))
    (should (equal (alist-get 'tokens entry) '((ws . "tropos"))))
    (should (equal (herdr-agent--session-id entry) '("herdr:claude" . "abc-123"))))
  (should (equal (alist-get 'agent (alist-get 'agent_session
                                              (herdr--terminal-entry
                                               '((address . "t2")
                                                 (labels . ((session.id . "s")
                                                            (session.agent . "codex")))))))
                 "codex"))
  (dolist (labels '(((ws . "tropos")) ((session.id . "") (session.path . "/tmp/y"))))
    (should-not (assq 'agent_session
                      (seq-filter #'cdr (herdr--terminal-entry
                                         `((address . "t3") (labels . ,labels))))))))

(ert-deftest herdr-terminal-entry-names-an-agent-only-where-one-runs ()
  (should (equal (alist-get 'agent (herdr--terminal-entry
                                    '((address . "t1") (status . ((app . "claude"))))))
                 "claude"))
  (should-not (alist-get 'agent (herdr--terminal-entry
                                 '((address . "t2") (argv . ("/bin/zsh"))))))
  (cl-letf (((symbol-function 'herdr-terminals)
             (lambda () '(((address . "t1") (status . ((app . "claude"))))
                          ((address . "t2"))))))
    (should (equal (mapcar (lambda (entry) (alist-get 'terminal_id entry))
                           (herdr-terminal-entries))
                   '("t1" "t2")))
    (should (equal (mapcar (lambda (entry) (alist-get 'terminal_id entry))
                           (herdr-agents))
                   '("t1")))))

(ert-deftest herdr-workspace-label-defaults-to-the-directory-name ()
  (let ((herdr-workspace-label-function #'herdr-default-workspace-label))
    (should (equal (herdr-workspace-label "/src/app/") "app"))
    (should (equal (herdr-workspace-label "/src/app/.worktrees/feat-x") "feat-x"))))

(ert-deftest herdr-current-workspace-label-defaults-to-the-project-root ()
  (let ((buffer-file-name "/src/app/lib/example.el")
        (herdr-project-root-function
         (lambda (directory)
           (and (string-prefix-p "/src/app/" directory) "/src/app/")))
        (herdr-workspace-label-function #'herdr-default-workspace-label))
    (should (equal (herdr-default-current-workspace-label) "app"))))

(ert-deftest herdr-display-buffer-uses-a-side-window ()
  (let ((buffer (get-buffer-create "*herdr: probe*"))
        (herdr-use-side-window t)
        (herdr-window-side 'right)
        (herdr-window-width 20)
        (herdr-display-buffer-action nil))
    (unwind-protect
        (let ((window (herdr-display-buffer buffer)))
          (should window)
          (should (eq (window-parameter window 'window-side) 'right))
          (should (equal (window-parameter window 'window-slot)
                         (buffer-local-value 'herdr--window-slot buffer)))
          (should (>= (buffer-local-value 'herdr--window-slot buffer)
                      herdr-window-slot-base))
          (should (eq (window-dedicated-p window) 'side)))
      (kill-buffer buffer))))

(ert-deftest herdr-killing-an-attached-terminal-can-find-its-window-a-buffer ()
  "A window dedicated with t rather than `side' makes
`switch-to-prev-buffer' an error, which is what kill-buffer advice that
looks for a replacement buffer runs into."
  (let ((buffer (generate-new-buffer "*herdr: probe term_dedicated*"))
        (herdr-use-side-window t)
        (herdr-window-side 'right)
        (herdr-display-buffer-action nil))
    (unwind-protect
        (let ((window (herdr-display-buffer buffer)))
          (should-not (eq (window-dedicated-p window) t))
          (with-selected-window window
            (should-not (condition-case err
                            (progn (switch-to-prev-buffer nil t) nil)
                          (error err)))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest herdr-ghostel-focus-event-drops-focus-loss-for-attached-terminals ()
  (let ((buffer (generate-new-buffer " *herdr focus*"))
        (herdr-report-focus-loss nil)
        calls)
    (unwind-protect
        (with-current-buffer buffer
          (setq-local ghostel--focus-state t)
          (cl-flet ((native (term gained) (push (list term gained) calls) t))
            (should (herdr--ghostel-focus-event #'native 'term nil))
            (should (equal calls '((term nil))))
            (setq calls nil)
            (setq herdr-terminal-id "term-1")
            (setq-local ghostel--focus-state t)
            (should-not (herdr--ghostel-focus-event #'native 'term nil))
            (should-not calls)
            (should-not ghostel--focus-state)
            (should (herdr--ghostel-focus-event #'native 'term t))
            (should (equal calls '((term t))))
            (let ((herdr-report-focus-loss t))
              (should (herdr--ghostel-focus-event #'native 'term nil)))
            (should (equal (car calls) '(term nil)))))
      (kill-buffer buffer))))

(ert-deftest herdr-display-buffer-gives-each-terminal-its-own-slot ()
  (let ((first (get-buffer-create "*herdr: one*"))
        (second (get-buffer-create "*herdr: two*"))
        (herdr-window-width 20))
    (unwind-protect
        (progn
          (herdr-display-buffer first)
          (herdr-display-buffer second)
          (should-not (equal (buffer-local-value 'herdr--window-slot first)
                             (buffer-local-value 'herdr--window-slot second))))
      (kill-buffer first)
      (kill-buffer second))))

(ert-deftest herdr-display-buffer-returns-a-window-without-side-windows ()
  (let ((buffer (get-buffer-create "*herdr: plain*"))
        (herdr-use-side-window nil)
        (herdr-display-buffer-action nil))
    (unwind-protect
        (let ((window (herdr-display-buffer buffer)))
          (should (windowp window))
          (should (eq (window-buffer window) buffer))
          (should-not (window-parameter window 'window-side)))
      (kill-buffer buffer))))

(ert-deftest herdr-display-buffer-action-overrides-the-side-window ()
  (let ((buffer (get-buffer-create "*herdr: override*"))
        (herdr-display-buffer-action '(display-buffer-same-window)))
    (unwind-protect
        (should-not (window-parameter (herdr-display-buffer buffer) 'window-side))
      (kill-buffer buffer))))

(ert-deftest herdr-claim-buffer-marks-and-announces-the-buffer ()
  (let ((buffer (get-buffer-create "*herdr: claimed*"))
        (announced nil))
    (unwind-protect
        (let ((herdr-buffer-functions (list (lambda (b) (push b announced)))))
          (should (eq (herdr-claim-buffer buffer "term_claim") buffer))
          (should (equal (buffer-local-value 'herdr-terminal-id buffer) "term_claim"))
          (should (equal announced (list buffer))))
      (kill-buffer buffer))))

(ert-deftest herdr-claim-buffer-pins-a-pinned-agent-to-its-last-row ()
  (let ((claude (get-buffer-create "*herdr: claude*"))
        (shell (get-buffer-create "*herdr: shell*"))
        (herdr-pinned-agents '("claude")))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-agents)
                   (lambda () '(((terminal_id . "term_claude") (agent . "claude"))))))
          (herdr-claim-buffer claude "term_claude")
          (herdr-claim-buffer shell "term_shell")
          (should (buffer-local-value 'herdr-pin-bottom-mode claude))
          (should (buffer-local-value 'herdr-hide-drawn-cursor-mode claude))
          (should-not (buffer-local-value 'herdr-hide-drawn-cursor-mode shell))
          (should (memq #'herdr--pin-bottom
                        (buffer-local-value 'window-scroll-functions claude)))
          (should-not (buffer-local-value 'herdr-pin-bottom-mode shell))
          (with-current-buffer claude (herdr-pin-bottom-mode -1))
          (should-not (memq #'herdr--pin-bottom
                            (buffer-local-value 'window-scroll-functions claude))))
      (kill-buffer claude)
      (kill-buffer shell))))

(ert-deftest herdr-pin-bottom-skips-the-anchor-while-rows-fill-the-window ()
  (let ((anchored 0))
    (with-temp-buffer
      (dotimes (i 500) (insert (format "row %d\n" i)))
      (set-window-buffer (selected-window) (current-buffer))
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) t))
                ((symbol-function 'herdr--bottom-anchor)
                 (lambda (_window) (setq anchored (1+ anchored)) nil)))
        (herdr--pin-bottom (selected-window) (point-min))
        (should (zerop anchored))
        (let ((rows (window-body-height)))
          (herdr--pin-bottom (selected-window)
                             (save-excursion (goto-char (point-max))
                                             (forward-line (- rows))
                                             (point)))
          (should (zerop anchored))
          (herdr--pin-bottom (selected-window)
                             (save-excursion (goto-char (point-max))
                                             (forward-line (- 1 rows))
                                             (point)))
          (should (= anchored 1)))))))

(ert-deftest herdr-pin-bottom-measures-the-same-rows-once ()
  (let ((anchored 0)
        (anchor (symbol-function 'herdr--bottom-anchor)))
    (with-temp-buffer
      (dotimes (i 500) (insert (format "row %d\n" i)))
      (set-window-buffer (selected-window) (current-buffer))
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) t))
                ((symbol-function 'herdr--fills-window-p) #'ignore)
                ((symbol-function 'ghostel--set-window-vscroll) #'ignore)
                ((symbol-function 'herdr--bottom-anchor)
                 (lambda (window)
                   (setq anchored (1+ anchored))
                   (funcall anchor window))))
        (let ((window (selected-window)))
          (herdr--pin-bottom window (window-start window))
          (should (= anchored 1))
          (herdr--pin-bottom window (window-start window))
          (save-excursion (goto-char (1- (point-max))) (insert "changed"))
          (herdr--pin-bottom window (window-start window))
          (should (= anchored 1))
          (save-excursion (goto-char (point-max)) (insert "row 500\n"))
          (herdr--pin-bottom window (window-start window))
          (should (= anchored 2)))))))

(ert-deftest herdr-pin-around-redraw-re-anchors-a-window-the-rows-no-longer-fill ()
  (with-temp-buffer
    (dotimes (i 500) (insert (format "row %d\n" i)))
    (set-window-buffer (selected-window) (current-buffer))
    (let ((window (selected-window))
          (redraw #'ignore)
          (past (save-excursion (goto-char (point-max))
                                (forward-line -3)
                                (point)))
          (history (save-excursion (goto-char (point-min))
                                   (forward-line 10)
                                   (point))))
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) t))
                ((symbol-function 'ghostel--set-window-vscroll) #'ignore))
        (set-window-start window past t)
        (herdr--pin-around-redraw redraw (current-buffer))
        (should (= (window-start window) past))
        (herdr-pin-bottom-mode)
        (herdr--pin-around-redraw redraw (current-buffer))
        (should (= (window-start window) (car (herdr--bottom-anchor window))))
        (should (< (window-start window) past))
        (set-window-start window history t)
        (herdr--pin-around-redraw redraw (current-buffer))
        (should (= (window-start window) history))))))

(ert-deftest herdr-pin-around-redraw-follows-output-that-grew-under-a-window ()
  (with-temp-buffer
    (dotimes (i 500) (insert (format "row %d\n" i)))
    (set-window-buffer (selected-window) (current-buffer))
    (let* ((window (selected-window))
           (anchored nil)
           (grow (lambda (buffer)
                   (with-current-buffer buffer
                     (save-excursion
                       (goto-char (point-max))
                       (dotimes (i 20) (insert (format "new %d\n" i)))))))
           (history (save-excursion (goto-char (point-min))
                                    (forward-line 10)
                                    (point))))
      (herdr-pin-bottom-mode)
      (cl-letf (((symbol-function 'derived-mode-p) (lambda (&rest _) t))
                ((symbol-function 'ghostel--set-window-vscroll) #'ignore)
                ((symbol-function 'ghostel--anchor-window)
                 (lambda (win &rest _) (push win anchored))))
        (set-window-start window (car (herdr--bottom-anchor window)) t)
        (should (herdr--following-p window))
        (herdr--pin-around-redraw grow (current-buffer))
        (should (equal anchored (list window)))
        (setq anchored nil)
        (set-window-start window history t)
        (herdr--pin-around-redraw grow (current-buffer))
        (should-not anchored)
        (should (= (window-start window) history))))))

(ert-deftest herdr-ultra-scroll-down-stops-at-the-last-row-when-pinned ()
  (with-temp-buffer
    (let ((clamped 0)
          (scroll (lambda (_delta) (signal 'end-of-buffer nil))))
      (cl-letf (((symbol-function 'herdr--pin-bottom)
                 (lambda (&rest _) (setq clamped (1+ clamped)))))
        (should-error (herdr--ultra-scroll-down scroll 10) :type 'end-of-buffer)
        (should (zerop clamped))
        (herdr-pin-bottom-mode)
        (herdr--ultra-scroll-down scroll 10)
        (should (= clamped 1))))))

(ert-deftest herdr-hide-drawn-cursor-clears-the-cell-under-the-cursor ()
  (with-temp-buffer
    (insert (propertize "abc" 'face '(:inverse-video t)))
    (progn
      (setq-local ghostel--cursor-char-pos 2)
      (herdr--hide-drawn-cursor (current-buffer))
      (should-not herdr--cursor-cell)
      (herdr-hide-drawn-cursor-mode)
      (should (equal (get-char-property 2 'face) '(:inverse-video nil)))
      (should (equal (get-char-property 1 'face) '(:inverse-video t)))
      (setq-local ghostel--cursor-char-pos 3)
      (herdr--hide-drawn-cursor (current-buffer))
      (should (equal (get-char-property 3 'face) '(:inverse-video nil)))
      (should (equal (get-char-property 2 'face) '(:inverse-video t)))
      (herdr-hide-drawn-cursor-mode -1)
      (should (equal (get-char-property 3 'face) '(:inverse-video t))))))

(ert-deftest herdr-hide-drawn-cursor-ignores-the-terminal-s-cursor-requests ()
  (with-temp-buffer
    (setq cursor-type 'box)
    (herdr-hide-drawn-cursor-mode)
    (should (local-variable-p 'ghostel-ignore-cursor-change))
    (should ghostel-ignore-cursor-change)
    (should (equal cursor-type (default-value 'cursor-type)))
    (herdr-hide-drawn-cursor-mode -1)
    (should-not (local-variable-p 'ghostel-ignore-cursor-change))))

(ert-deftest herdr-terminal-buffer-needs-a-live-process ()
  (let ((buffer (get-buffer-create "*herdr: lookup*")))
    (unwind-protect
        (progn
          (herdr-claim-buffer buffer "term_lookup")
          (should-not (herdr-terminal-buffer "term_lookup"))
          (start-process "herdr-test-sleep" buffer "sleep" "30")
          (should (eq (herdr-terminal-buffer "term_lookup") buffer))
          (should-not (herdr-terminal-buffer "term_missing")))
      (when-let* ((process (get-buffer-process buffer))) (delete-process process))
      (kill-buffer buffer))))

(ert-deftest herdr-sessions-dedups-terminals-preferring-live-buffers ()
  (let ((buffer (get-buffer-create "*herdr: session*")))
    (unwind-protect
        (let* ((bare '((kind . "herdr") (terminal_id . "term_dup") (agent . "claude")
                       (terminal_title_stripped . "bare")))
               (rich `((kind . "editor") (terminal_id . "term_dup")
                       (label . "rich") (buffer . ,buffer)))
               (other '((kind . "herdr") (terminal_id . "term_other") (agent . "codex")))
               (herdr-session-functions
                (list (lambda () (list bare other)) (lambda () (list rich)))))
          (cl-letf (((symbol-function 'herdr-available-p) (lambda () t)))
            (let ((sessions (herdr-sessions)))
              (should (= (length sessions) 2))
              (should (equal (herdr--entry-label (car sessions)) "rich"))
              (should (equal (alist-get 'terminal_id (cadr sessions)) "term_other")))))
      (kill-buffer buffer))))

(defvar herdr-tests--requests nil)

(defun herdr-tests--send-request (method _params _timeout)
  (let ((core (file-name-base (herdr-socket-file))))
    (when (equal core "gone")
      (signal 'herdr-error (list "no herdr socket")))
    (push (cons core method) herdr-tests--requests)
    (pcase method
      ("server.status" '((live . 1)))
      ("terminal.list" `((terminals ((address . ,(concat "t_" core))
                                     (status . ((app . "claude")))))))
      (_ '((ok . t))))))

(defmacro herdr-tests--with-servers (&rest body)
  "Run BODY against the fake core \"alpha\", with \"gone\" a dead one."
  (declare (indent 0) (debug (body)))
  `(let ((herdr-tests--requests nil)
         (herdr-socket-path "/tmp/alpha.sock")
         (herdr-session-functions '(herdr-agent-sessions)))
     (cl-letf (((symbol-function 'herdr--send-request) #'herdr-tests--send-request))
       ,@body)))

(defun herdr-tests--request-count (core method)
  (cl-count (cons core method) herdr-tests--requests :test #'equal))

(ert-deftest herdr-sessions-asks-the-core-once ()
  (herdr-tests--with-servers
    (should (equal (mapcar (lambda (entry) (alist-get 'terminal_id entry))
                           (herdr-sessions))
                   '("t_alpha")))
    (should (equal herdr-tests--requests '(("alpha" . "terminal.list"))))))

(ert-deftest herdr-sessions-tell-how-the-core-was-read ()
  (herdr-tests--with-servers
    (let* ((reads nil)
           (herdr--session-read-functions
            (list (lambda (core error) (push (list core (car error)) reads)))))
      (herdr-sessions)
      (let ((herdr-socket-path "/tmp/gone.sock"))
        (should-not (herdr-sessions)))
      (should (equal reads '((nil herdr-error) (nil nil)))))))

(ert-deftest herdr-request-cache-answers-a-repeated-read-once ()
  (herdr-tests--with-servers
    (herdr-with-request-cache
      (herdr-available-p)
      (herdr-available-p)
      (herdr-sessions)
      (herdr-sessions))
    (should (= (herdr-tests--request-count "alpha" "server.status") 1))
    (should (= (herdr-tests--request-count "alpha" "terminal.list") 1))))

(ert-deftest herdr-request-cache-forgets-reads-after-a-change ()
  (herdr-tests--with-servers
    (herdr-with-request-cache
      (herdr-agents)
      (herdr-request "terminal.send")
      (herdr-agents))
    (should (= (herdr-tests--request-count "alpha" "terminal.list") 2))))

(ert-deftest herdr-request-cache-shares-answers-herdr-sessions-leaves-intact ()
  (herdr-tests--with-servers
    (herdr-with-request-cache
      (should (eq (herdr-terminals) (herdr-terminals)))
      (let ((terminal (car (herdr-terminals))))
        (herdr-sessions)
        (should (equal (alist-get 'address terminal) "t_alpha"))
        (should-not (assq 'server_key terminal))))))

(ert-deftest herdr-server-key-resolves-an-existing-socket-once ()
  (let* ((directory (make-temp-file "herdr-key" t))
         (socket (expand-file-name "herdr.sock" directory))
         (herdr-socket-path socket)
         (resolved 0))
    (unwind-protect
        (cl-letf* ((resolve (symbol-function 'herdr--resolve-server-key))
                   ((symbol-function 'herdr--resolve-server-key)
                    (lambda (path) (cl-incf resolved) (funcall resolve path))))
          (write-region "" nil socket)
          (should (equal (herdr-server-key) (herdr-server-key)))
          (should (= resolved 1))
          (delete-file socket)
          (herdr-server-key)
          (herdr-server-key)
          (should (= resolved 3)))
      (remhash socket herdr--server-keys)
      (delete-directory directory t))))

(ert-deftest herdr-directory-cache-reads-each-directory-once ()
  (let* ((directory (make-temp-file "herdr-dir" t))
         (link (concat directory "-link"))
         (reads 0))
    (unwind-protect
        (cl-letf* ((attributes (symbol-function 'file-attributes))
                   ((symbol-function 'file-attributes)
                    (lambda (file &rest rest) (cl-incf reads) (apply attributes file rest))))
          (make-symbolic-link directory link)
          (herdr-with-directory-cache
            (dotimes (_ 3)
              (should (herdr--same-directory-p directory link))))
          (should (= reads 2))
          (should-not (herdr--same-directory-p directory temporary-file-directory)))
      (delete-file link)
      (delete-directory directory t))))

(ert-deftest herdr-request-without-cache-asks-every-time ()
  (herdr-tests--with-servers
    (herdr-agents)
    (herdr-agents)
    (should (= (herdr-tests--request-count "alpha" "terminal.list") 2))))

(defmacro herdr-tests--with-socket-server (respond &rest body)
  "Run BODY with `herdr-socket-path' served by RESPOND.
RESPOND is called with each connection and the request line it sent."
  (declare (indent 1) (debug (form body)))
  `(let* ((directory (make-temp-file "herdr-async" t))
          (herdr-socket-path (expand-file-name "herdr.sock" directory))
          (server (make-network-process
                   :name "herdr-test-server" :server t :family 'local
                   :service herdr-socket-path :noquery t
                   :filter (lambda (connection line)
                             (funcall ,respond connection
                                      (herdr--decode (string-trim line)))))))
     (unwind-protect
         (progn ,@body)
       (delete-process server)
       (delete-directory directory t))))

(defun herdr-tests--wait-until (predicate)
  "Run the event loop until PREDICATE holds, for at most two seconds."
  (let ((deadline (+ (float-time) 2)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.01))
    (funcall predicate)))

(ert-deftest herdr-request-async-returns-before-herdr-answers ()
  (let ((buffers (herdr-tests--api-buffers))
        answer)
    (herdr-tests--with-socket-server
        (lambda (connection request)
          (process-send-string
           connection
           (format "{\"id\":%S,\"result\":{\"method\":%S}}\n"
                   (alist-get 'id request) (alist-get 'method request))))
      (should (processp (herdr-request-async "agent.list" nil
                                             (lambda (result) (setq answer result)))))
      (should-not answer)
      (should (herdr-tests--wait-until (lambda () answer)))
      (should (equal answer '((method . "agent.list"))))
      (should (= (herdr-tests--api-buffers) buffers)))))

(ert-deftest herdr-request-async-hands-errors-to-the-errback ()
  (let (failure)
    (herdr-tests--with-socket-server
        (lambda (connection request)
          (if (equal (alist-get 'method request) "agent.get")
              (process-send-string
               connection
               (format "{\"id\":%S,\"error\":{\"code\":\"agent_not_found\",\"message\":\"gone\"}}\n"
                       (alist-get 'id request)))
            (delete-process connection)))
      (herdr-request-async "agent.get" '((target . "t1")) #'ignore
                           (lambda (err) (setq failure err)))
      (should (herdr-tests--wait-until (lambda () failure)))
      (should (equal failure '(herdr-api-error "agent_not_found" "gone")))
      (setq failure nil)
      (herdr-request-async "agent.list" nil #'ignore (lambda (err) (setq failure err)))
      (should (herdr-tests--wait-until (lambda () failure)))
      (should (eq (car failure) 'herdr-error)))
    (let ((herdr-socket-path "/nonexistent/herdr.sock")
          failure)
      (should-not (herdr-request-async "ping" nil #'ignore
                                       (lambda (err) (setq failure err))))
      (should (eq (car failure) 'herdr-error)))))

(defvar native-comp-enable-subr-trampolines)

(defvar herdr-tests--waits nil
  "Names of the primitives that wait on another process, newest first.")

(defvar herdr-tests--async-requests nil
  "Each `herdr-request-async' call as (SOCKET METHOD PARAMS CALLBACK ERRBACK).
Newest first; the test settles one by calling its CALLBACK or ERRBACK.")

(defmacro herdr-tests--with-async-herdr (&rest body)
  "Run BODY with herdr reached only through captured asynchronous requests.
A primitive that waits on another process records its name in
`herdr-tests--waits', and `herdr--send-request' then fails as an
unreachable herdr does."
  (declare (indent 0) (debug (body)))
  `(let ((herdr-tests--waits nil)
         (herdr-tests--async-requests nil)
         (native-comp-enable-subr-trampolines nil))
     (cl-letf (((symbol-function 'herdr-request-async)
                (lambda (method params callback &optional errback _timeout)
                  (push (list (herdr-socket-file) method params callback errback)
                        herdr-tests--async-requests)
                  t))
               ((symbol-function 'herdr--send-request)
                (lambda (&rest _)
                  (push 'herdr--send-request herdr-tests--waits)
                  (signal 'herdr-error (list "no herdr socket"))))
               ((symbol-function 'herdr--read-line)
                (lambda (&rest _) (push 'herdr--read-line herdr-tests--waits) nil))
               ((symbol-function 'herdr--await)
                (lambda (&rest _) (push 'herdr--await herdr-tests--waits) nil))
               ((symbol-function 'process-file)
                (lambda (&rest _) (push 'process-file herdr-tests--waits) 1))
               ((symbol-function 'process-lines)
                (lambda (&rest _) (push 'process-lines herdr-tests--waits) nil))
               ((symbol-function 'shell-command-to-string)
                (lambda (&rest _) (push 'shell-command-to-string herdr-tests--waits) ""))
               ((symbol-function 'call-process-region)
                (lambda (&rest _) (push 'call-process-region herdr-tests--waits) 1))
               ((symbol-function 'call-process)
                (lambda (&rest _) (push 'call-process herdr-tests--waits) 1))
               ((symbol-function 'accept-process-output)
                (lambda (&rest _) (push 'accept-process-output herdr-tests--waits) nil)))
       ,@body)))

(defun herdr-tests--async-request (socket method)
  "Return the newest captured request of METHOD to SOCKET."
  (seq-find (lambda (request)
              (and (equal (nth 0 request) socket) (equal (nth 1 request) method)))
            herdr-tests--async-requests))

(defun herdr-tests--async-count (socket method)
  "Return how many requests of METHOD went to SOCKET."
  (cl-count-if (lambda (request)
                 (and (equal (nth 0 request) socket) (equal (nth 1 request) method)))
               herdr-tests--async-requests))

(ert-deftest herdr-prefetch-rounds-reruns-as-each-server-settles-and-sends-writes-after ()
  (herdr-tests--with-async-herdr
    (let* ((alpha "/tmp/herdr-rounds-alpha.sock")
           (silent "/tmp/herdr-rounds-silent.sock")
           (agents '((agents ((terminal_id . "t1") (agent . "claude")))))
           (runs 0)
           (write-answers nil)
           (results nil)
           (errors nil))
      (herdr-prefetch-rounds
       (lambda ()
         (cl-incf runs)
         (let ((answers
                (mapcar (lambda (socket)
                          (let ((herdr-socket-path socket))
                            (cons socket
                                  (condition-case nil
                                      (or (herdr-request "agent.list") 'unreachable)
                                    (herdr-error 'unreachable)))))
                        (list alpha silent))))
           (unless (eq (alist-get alpha answers nil nil #'equal) 'unreachable)
             (let ((herdr-socket-path alpha))
               (push (herdr-request "terminal.label" '((terminal . "t1") (labels . ((name . "kept")))))
                     write-answers)))
           answers))
       (lambda (value) (push value results))
       (lambda (error) (push error errors)))
      (should (= runs 1))
      (should (= (herdr-tests--async-count alpha "agent.list") 1))
      (should (= (herdr-tests--async-count silent "agent.list") 1))
      (should-not results)
      (funcall (nth 3 (herdr-tests--async-request alpha "agent.list")) agents)
      (should (= runs 2))
      (should-not results)
      (should (equal write-answers '(nil)))
      (should (= (herdr-tests--async-count alpha "terminal.label") 1))
      (should (= (herdr-tests--async-count silent "agent.list") 1))
      (when-let* ((written (nth 3 (herdr-tests--async-request alpha "terminal.label"))))
        (funcall written '((ok . t))))
      (should-not results)
      (funcall (nth 4 (herdr-tests--async-request silent "agent.list"))
               '(herdr-error "Timed out waiting for herdr response"))
      (should (equal results `(((,alpha . ,agents) (,silent . unreachable)))))
      (should-not errors)
      (should (= (herdr-tests--async-count silent "agent.list") 1))
      (should (= (herdr-tests--async-count alpha "agent.list") 1))
      (should (= (herdr-tests--async-count alpha "terminal.label") 1))
      (should-not (delq nil write-answers))
      (should-not herdr-tests--waits))))

(ert-deftest herdr-prefetch-rounds-stops-a-server-after-its-discovery-rounds ()
  (herdr-tests--with-async-herdr
    (let ((herdr-socket-path "/tmp/herdr-rounds-deep.sock")
          (herdr-discovery-rounds 2)
          (runs 0)
          (answered nil)
          (results nil))
      (herdr-prefetch-rounds
       (lambda ()
         (cl-incf runs)
         (let ((step 0))
           (while (condition-case nil
                      (herdr-request "pane.list" `((step . ,step)))
                    (herdr-error nil))
             (cl-incf step))
           step))
       (lambda (value) (push value results)))
      (dotimes (_ 10)
        (when-let* ((request (seq-find (lambda (request) (not (memq request answered)))
                                       (reverse herdr-tests--async-requests))))
          (push request answered)
          (funcall (nth 3 request) '((panes)))))
      (should (= runs 3))
      (should (equal results '(2)))
      (should-not herdr-tests--waits))))

(ert-deftest herdr-prefetch-rounds-settles-every-follower-when-one-signals ()
  (herdr-tests--with-async-herdr
    (let* ((herdr-socket-path "/tmp/herdr-rounds-follow.sock")
           (agents '((agents ((terminal_id . "t1")))))
           (read (lambda ()
                   (condition-case nil
                       (herdr-request "agent.list")
                     (herdr-error 'unreachable))))
           (results nil)
           (lead (herdr-prefetch-rounds
                  read (lambda (value) (push (cons 'lead value) results)))))
      (herdr-prefetch-rounds read (lambda (_) (error "Follower failed")) nil lead)
      (herdr-prefetch-rounds
       read (lambda (value) (push (cons 'second value) results)) nil lead)
      (should (= (herdr-tests--async-count herdr-socket-path "agent.list") 1))
      (should-error
       (funcall (nth 3 (herdr-tests--async-request herdr-socket-path "agent.list"))
                agents))
      (should (equal (alist-get 'lead results) agents))
      (should (equal (alist-get 'second results) agents))
      (should-not herdr-tests--waits))))

(ert-deftest herdr-prefetch-rounds-asks-again-what-an-earlier-call-read-before-a-write ()
  (herdr-tests--with-async-herdr
    (let* ((herdr-socket-path "/tmp/herdr-rounds-write.sock")
           (read (lambda ()
                   (condition-case nil
                       (herdr-request "terminal.list")
                     (herdr-error 'unreachable))))
           (results nil)
           (lead (herdr-prefetch-rounds read #'ignore)))
      (herdr--payload "terminal.rm" '((terminal . "t1")))
      (herdr-prefetch-rounds read (lambda (value) (push value results)) nil lead)
      (should (= (herdr-tests--async-count herdr-socket-path "terminal.list") 2))
      (funcall (nth 3 (herdr-tests--async-request herdr-socket-path "terminal.list"))
               '((terminals)))
      (should (equal results '(((terminals)))))
      (should-not herdr-tests--waits))))

(ert-deftest herdr-prefetch-rounds-records-a-read-it-does-not-know-as-a-lookup ()
  (herdr-tests--with-async-herdr
    (let ((herdr-socket-path "/tmp/herdr-rounds-explain.sock")
          (explanation '((explanation . "waiting on input")))
          (results nil))
      (herdr-prefetch-rounds
       (lambda ()
         (condition-case nil
             (herdr-request "agent.explain" '((target . "t1")))
           (herdr-error 'unreachable)))
       (lambda (value) (push value results)))
      (should-not results)
      (funcall (nth 3 (herdr-tests--async-request herdr-socket-path "agent.explain"))
               explanation)
      (should (equal results (list explanation)))
      (should (= (herdr-tests--async-count herdr-socket-path "agent.explain") 1))
      (should-not herdr-tests--waits))))

(ert-deftest herdr-visit-shows-a-live-buffer-instead-of-attaching ()
  (let ((buffer (get-buffer-create "*herdr: visit*"))
        (herdr--recent-session-targets nil)
        (popped nil))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer) (lambda (b &rest _) (setq popped b)))
                  ((symbol-function 'herdr-attach-entry)
                   (lambda (&rest _) (error "Should not attach an attached session"))))
          (should (eq (herdr-visit `((buffer . ,buffer)
                                     (agent . "claude")
                                     (server_key . "/servers/a.sock")
                                     (terminal_id . "shared")))
                      buffer))
          (should (eq popped buffer))
          (should (equal herdr--recent-session-targets
                         '(("/servers/a.sock" . "shared")))))
      (kill-buffer buffer))))

(ert-deftest herdr-visit-attaches-a-session-without-a-buffer ()
  (cl-letf (((symbol-function 'herdr-attach-entry) (lambda (_entry) 'attached)))
    (should (eq (herdr-visit '((terminal_id . "term_cold"))) 'attached))))

(ert-deftest herdr-attach-entry-lets-a-hook-claim-the-entry ()
  (let* ((claimed (get-buffer-create "*herdr: claimed*"))
         (seen nil)
         (herdr-attach-functions
          (list (lambda (entry) (setq seen entry) claimed))))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-attach-terminal)
                   (lambda (&rest _) (error "Should not attach a terminal"))))
          (should (eq (herdr-attach-entry '((agent . "claude") (terminal_id . "term_1")))
                      claimed))
          (should (equal (alist-get 'terminal_id seen) "term_1")))
      (kill-buffer claimed))))

(ert-deftest herdr-attach-entry-falls-through-to-the-terminal ()
  (let ((herdr-attach-functions (list (lambda (_entry) nil)))
        (attached nil))
    (cl-letf (((symbol-function 'herdr-attach-terminal)
               (lambda (terminal-id &rest _) (setq attached terminal-id) 'buffer)))
      (should (eq (herdr-attach-entry '((agent . "codex") (terminal_id . "term_2")))
                  'buffer))
      (should (equal attached "term_2")))))

(ert-deftest herdr-agent-attachment-runs-the-registered-adapter ()
  (let* ((terminal-id "term-claude")
         (entry `((agent . "claude")
                  (cwd . ,default-directory)
                  (terminal_id . ,terminal-id)
                  (agent_status . "idle")))
         (buffer (generate-new-buffer " *herdr: claude*"))
         (process (start-process "herdr-claude" buffer "sleep" "30"))
         (herdr-agent--adapters nil)
         phases session
         (adapter (lambda (_session phase &optional _context)
                    (push phase phases))))
    (herdr-agent-register-adapter "claude" adapter)
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-attach-terminal)
                   (lambda (&rest _) buffer)))
          (should (eq (herdr-attach-entry entry) buffer))
          (setq session (herdr-agent-find (herdr-server-key) terminal-id))
          (should session)
          (should (equal (nreverse phases) '(:adopted :attached))))
      (when session
        (herdr-agent-detach session))
      (herdr-agent-unregister-adapter "claude" adapter)
      (when (process-live-p process)
        (delete-process process))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest herdr-project-root-asks-projectile-only-when-loaded ()
  (cl-letf (((symbol-function 'projectile-project-root) (lambda (&rest _) "/p/projectile/"))
            ((symbol-function 'project-current) (lambda (&rest _) nil)))
    (should-not (featurep 'projectile))
    (should-not (herdr-project-root "/tmp"))
    (unwind-protect
        (progn
          (provide 'projectile)
          (should (equal (herdr-project-root "/tmp") "/p/projectile/")))
      (setq features (delq 'projectile features)))))

(ert-deftest herdr-start-server-runs-in-home-with-global-environment ()
  (let (seen)
    (with-temp-buffer
      (setq default-directory temporary-file-directory)
      (setq-local process-environment
                  (cons "HERDR_TEST_PROJECT_ONLY=1" process-environment))
      (cl-letf (((symbol-function 'executable-find) (lambda (&rest _) t))
                ((symbol-function 'herdr-available-p) (lambda () t))
                ((symbol-function 'call-process-shell-command)
                 (lambda (&rest _)
                   (push (list default-directory
                               (getenv "HERDR_TEST_PROJECT_ONLY"))
                         seen))))
        (herdr-start-server)
        (herdr-start-server "/tmp")))
    (should (equal (nreverse seen)
                   (list (list (file-name-as-directory (expand-file-name "~/")) nil)
                         (list "/tmp/" nil))))))

(ert-deftest herdr-process-environment-points-at-our-socket ()
  (let ((herdr-socket-path "/tmp/probe/herdr.sock"))
    (should (member "HC_SOCKET=/tmp/probe/herdr.sock"
                    (herdr-process-environment)))))

(ert-deftest herdr-start-server-if-needed-starts-one-when-missing ()
  (let ((started 0))
    (cl-letf (((symbol-function 'herdr-available-p) (lambda () nil))
              ((symbol-function 'herdr-start-server)
               (lambda () (cl-incf started) t)))
      (let ((herdr-auto-start-server t))
        (should (herdr-start-server-if-needed))
        (should (= started 1)))
      (let ((herdr-auto-start-server nil))
        (should-error (herdr-start-server-if-needed) :type 'herdr-error)
        (should (= started 1)))))
  (cl-letf (((symbol-function 'herdr-available-p) (lambda () t))
            ((symbol-function 'herdr-start-server)
             (lambda () (error "Should not start a second server"))))
    (should (herdr-start-server-if-needed))))

(ert-deftest herdr-start-server-needs-the-executable ()
  (let ((herdr-executable "herdr-that-is-not-installed"))
    (cl-letf (((symbol-function 'call-process-shell-command)
               (lambda (&rest _) (error "Should not run a missing executable"))))
      (should-error (herdr-start-server) :type 'herdr-error))))

(ert-deftest herdr-live-server-answers-its-status ()
  (let ((herdr-socket-path nil))
    (unless (herdr-available-p)
      (ert-skip "no herdr server running"))
    (should (alist-get 'version (herdr-request "server.status")))
    (should (listp (herdr-agents)))))

(ert-deftest herdr-ghostel-error-survives-terminal-cleanup ()
  (let ((buffer (generate-new-buffer " *herdr-failed-attach*"))
        (diagnostics (generate-new-buffer " *herdr-error-test*"))
        (require-feature (symbol-function 'require))
        (ghostel-mode-hook nil)
        (herdr-terminal-backend 'ghostel)
        (create-buffer (symbol-function 'get-buffer-create))
        warnings)
    (unwind-protect
        (cl-letf (((symbol-function 'require)
                   (lambda (feature &rest args)
                     (if (eq feature 'ghostel) t
                       (apply require-feature feature args))))
                  ((symbol-function 'get-buffer-create)
                   (lambda (name &rest args)
                     (if (equal name "*herdr-errors*") diagnostics
                       (apply create-buffer name args))))
                  ((symbol-function 'display-warning)
                   (lambda (_type message &rest _) (push message warnings)))
                  ((symbol-function 'ghostel-exec)
                   (lambda (target &rest _)
                     (with-current-buffer target
                       (kill-all-local-variables)
                       (setq-local ghostel--term 'native)
                       (run-hooks 'ghostel-mode-hook))))
                  ((symbol-function 'ghostel--copy-all-text)
                   (lambda (_term)
                     "herdr: server shut down: terminal attach failed: terminal term-missing not found\n")))
          (with-current-buffer buffer
            (setq herdr-terminal-id "term-missing"
                  herdr-terminal-server-key "/state/herdr-core/default/default.sock"))
          (herdr--terminal-exec buffer "herdr" nil)
          (with-current-buffer buffer
            (should (memq #'herdr--terminal-exited ghostel-exit-functions))
            (should (= (point-min) (point-max)))
            (run-hook-with-args 'ghostel-exit-functions buffer "finished\n")
            (run-hook-with-args 'ghostel-exit-functions buffer "finished\n"))
          (kill-buffer buffer)
          (should (= 1 (length warnings)))
          (should (string-match-p "herdr term-missing: " (car warnings)))
          (with-current-buffer diagnostics
            (should buffer-read-only)
            (should (string-match-p "terminal term-missing not found" (buffer-string)))
            (should (string-match-p "/state/herdr-core/default/default.sock"
                                    (buffer-string)))))
      (when (buffer-live-p buffer) (kill-buffer buffer))
      (kill-buffer diagnostics))))

(ert-deftest herdr-terminal-deliberate-close-and-normal-detach-are-quiet ()
  (with-temp-buffer
    (setq herdr-terminal-id "term-1")
    (setq-local ghostel--term 'native)
    (cl-letf (((symbol-function 'ghostel--copy-all-text) (lambda (_term) nil))
              ((symbol-function 'display-warning)
               (lambda (&rest _) (ert-fail "Unexpected exit warning"))))
      (herdr--terminal-exited (current-buffer) "finished\n")
      (insert "herdr: an earlier error\nherdr: detached from server\n")
      (herdr--terminal-exited (current-buffer) "finished\n")
      (should-not herdr--terminal-error-reported)
      (insert "herdr: server shut down: terminal term-1 exited\n")
      (herdr--terminal-exited (current-buffer) "finished\n")
      (should-not herdr--terminal-error-reported)
      (insert "herdr: server shut down: terminal attach taken over\n")
      (herdr--terminal-closing)
      (herdr--terminal-exited (current-buffer) "deleted\n")
      (should-not herdr--terminal-error-reported))))

(defun herdr-tests--terminal-process (buffer)
  "Return a live process showing BUFFER to end in a test."
  (make-process :name "herdr-test-terminal" :buffer buffer
                :command '("sh" "-c" "sleep 30") :noquery t))

(ert-deftest herdr-terminal-exit-announces-a-process-that-ended ()
  (let* ((buffer (generate-new-buffer " *herdr-ended*"))
         (exits nil)
         (herdr-terminal-exit-functions
          (list (lambda (ended event) (push (cons ended event) exits))))
         (process (herdr-tests--terminal-process buffer)))
    (unwind-protect
        (progn
          (herdr--watch-terminal-exit buffer)
          (should (process-get process 'herdr--terminal-exit-watched))
          (delete-process process)
          (accept-process-output process 1)
          (should (equal (caar exits) buffer))
          (should (string-prefix-p "killed" (cdar exits))))
      (when (process-live-p process) (delete-process process))
      (kill-buffer buffer))))

(ert-deftest herdr-terminal-exit-keeps-a-deliberate-close-to-itself ()
  (let* ((buffer (generate-new-buffer " *herdr-closed*"))
         (exits nil)
         (herdr-terminal-exit-functions
          (list (lambda (&rest _) (push t exits))))
         (process (herdr-tests--terminal-process buffer)))
    (unwind-protect
        (progn
          (with-current-buffer buffer (herdr--terminal-closing))
          (herdr--watch-terminal-exit buffer)
          (delete-process process)
          (accept-process-output process 1)
          (should-not exits))
      (when (process-live-p process) (delete-process process))
      (kill-buffer buffer))))

(ert-deftest herdr-terminal-exit-lets-the-backend-sentinel-run ()
  (let* ((buffer (generate-new-buffer " *herdr-chain*"))
         (events nil)
         (process (herdr-tests--terminal-process buffer)))
    (unwind-protect
        (progn
          (set-process-sentinel process
                                (lambda (_process event) (push event events)))
          (herdr--watch-terminal-exit buffer)
          (delete-process process)
          (accept-process-output process 1)
          (should (string-prefix-p "killed" (car events)))
          (should (= (length events) 1)))
      (when (process-live-p process) (delete-process process))
      (kill-buffer buffer))))

(ert-deftest herdr-claim-buffer-watches-for-its-terminal-ending ()
  (with-temp-buffer
    (let ((process (herdr-tests--terminal-process (current-buffer))))
      (unwind-protect
          (progn
            (let ((herdr-socket-path "/tmp/herdr.sock"))
              (herdr-claim-buffer (current-buffer) "t1" "claude"))
            (should (equal herdr-terminal-id "t1"))
            (should (equal herdr-terminal-server-key (let ((herdr-socket-path "/tmp/herdr.sock"))
                                                       (herdr-server-key))))
            (should (process-get process 'herdr--terminal-exit-watched)))
        (when (process-live-p process) (delete-process process))))))

(ert-deftest herdr-terminal-reason-keeps-a-fault-and-drops-a-plain-ending ()
  (should-not (herdr--terminal-error-reason
               "herdr: server shut down: terminal term_65ba exited\n"))
  (should-not (herdr--terminal-error-reason "herdr: detached from server\n"))
  (should (equal (herdr--terminal-error-reason
                  "herdr: server shut down: terminal attach taken over\n")
                 "server shut down: terminal attach taken over"))
  (should (equal (herdr--terminal-error-reason
                  "herdr: lost connection to server: broken pipe\n")
                 "lost connection to server: broken pipe"))
  (should-not (herdr--terminal-error-reason
               (concat "herdr: lost connection to server: broken pipe\n"
                       "herdr: server shut down: terminal term_65ba exited\n"))))

(ert-deftest herdr-takes-a-harness-preamble-off-a-title-and-nothing-else ()
  (dolist (case '(("π > Notizen für Slides" . "Notizen für Slides")
                  ("π ∴ Slides" . "Slides")
                  ("π ⠋ working now" . "working now")
                  ("π 🌓 moon phase" . "moon phase")
                  ("π | ascii spinner" . "ascii spinner")))
    (should (equal (herdr--undecorated-label (car case)) (cdr case))))
  (dolist (kept '("π Notizen" "π calculation of π" "π" "π >" "◑ peira migration"
                  "plain title" "" "a π b"))
    (should (equal (herdr--undecorated-label kept) kept)))
  (should-not (herdr--undecorated-label nil))
  (should (equal (herdr--undecorated-label 42) 42))
  (let ((herdr-entry-label-decorations '("\\`\\(" "\\`π > ")))
    (should (equal (herdr--undecorated-label "π > kept") "kept"))))

(ert-deftest herdr-leaves-a-named-entry-its-name ()
  (should (equal (herdr--entry-label '((name . "π > mine")
                                       (terminal_title_stripped . "π > other")))
                 "π > mine"))
  (should (equal (herdr--entry-label '((terminal_title_stripped . "π > other")))
                 "other")))

;;;; Buffers following their labels

(defun herdr-tests--terminal-buffer (name terminal given)
  "Return a live buffer NAME showing TERMINAL, named GIVEN by herdr."
  (let ((buffer (generate-new-buffer name)))
    (with-current-buffer buffer
      (setq-local herdr-terminal-id terminal
                  herdr-terminal-server-key "/tmp/a.sock"
                  herdr--buffer-name given))
    (make-process :name "herdr-follow" :buffer buffer
                  :command '("sleep" "30") :noquery t)
    buffer))

(ert-deftest herdr-follow-labels-renames-the-buffers-herdr-named ()
  (let* ((herdr-buffer-name-function
          (lambda (label &rest _) (format "*herdr-follow: %s*" label)))
         (placeholder (herdr-tests--terminal-buffer
                       "*herdr-follow: agent*" "t1" "*herdr-follow: agent*"))
         (by-hand (herdr-tests--terminal-buffer
                   "*herdr-follow: mine*" "t2" "*herdr-follow: agent-2*")))
    (unwind-protect
        (progn
          (herdr-follow-labels
           '(((server_key . "/tmp/a.sock") (terminal_id . "t1")
              (terminal_title_stripped . "Tailscale to WireGuard replacement"))
             ((server_key . "/tmp/a.sock") (terminal_id . "t2")
              (terminal_title_stripped . "Another topic"))))
          (should (equal (buffer-name placeholder)
                         "*herdr-follow: Tailscale to WireGuard replacement*"))
          (should (equal (buffer-local-value 'herdr--buffer-name placeholder)
                         (buffer-name placeholder)))
          (should (equal (buffer-name by-hand) "*herdr-follow: mine*")))
      (let ((kill-buffer-query-functions nil))
        (mapc #'kill-buffer (list placeholder by-hand))))))

(ert-deftest herdr-attach-terminal-remembers-the-name-it-gave ()
  (let ((herdr-buffer-name-function
         (lambda (label &rest _) (format "*herdr-given: %s*" label)))
        buffer)
    (unwind-protect
        (cl-letf (((symbol-function 'herdr--terminal-exec)
                   (lambda (target &rest _)
                     (make-process :name "herdr-given" :buffer target
                                   :command '("sleep" "30") :noquery t)
                     target)))
          (setq buffer (herdr-attach-terminal "t9" :label "Claude Code"))
          (should (equal (buffer-local-value 'herdr--buffer-name buffer)
                         "*herdr-given: Claude Code*")))
      (when (buffer-live-p buffer)
        (let ((kill-buffer-query-functions nil))
          (kill-buffer buffer))))))

(ert-deftest herdr-tell-appearance-reports-each-change-to-listed-agents ()
  (let ((claude (generate-new-buffer " *herdr-claude-test*"))
        (codex (generate-new-buffer " *herdr-codex-test*"))
        (appearance 'dark)
        (sent nil))
    (unwind-protect
        (progn
          (with-current-buffer claude (setq herdr-terminal-id "term_a"))
          (with-current-buffer codex (setq herdr-terminal-id "term_b"))
          (cl-letf (((symbol-function 'get-buffer-process) (lambda (_) 'process))
                    ((symbol-function 'process-live-p) #'identity)
                    ((symbol-function 'herdr--appearance) (lambda () appearance))
                    ((symbol-function 'herdr-agents)
                     (lambda ()
                       '(((terminal_id . "term_a") (agent . "claude"))
                         ((terminal_id . "term_b") (agent . "codex")))))
                    ((symbol-function 'herdr-terminal-send)
                     (lambda (text &optional _) (push (cons (current-buffer) text) sent))))
            (herdr-tell-appearance)
            (herdr-tell-appearance)
            (setq appearance 'light)
            (herdr-tell-appearance)))
      (mapc #'kill-buffer (list claude codex)))
    (should (equal (reverse sent)
                   `((,claude . "\e[?997;1n") (,claude . "\e[?997;2n"))))))

(ert-deftest herdr-terminal-agent-name-maps-a-reported-app-to-its-harness ()
  (should (equal (herdr--terminal-agent-name
                  '((status (app . "claude-code") (state . "idle")) (argv "claude")))
                 "claude"))
  (should (equal (herdr--terminal-agent-name '((status (app . "codex")))) "codex"))
  (should (equal (herdr--terminal-agent-name '((argv "/usr/bin/sh"))) "sh")))

(provide 'herdr-tests)
;;; herdr-tests.el ends here
