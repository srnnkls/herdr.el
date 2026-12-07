;;; herdr-agent.el --- Manage herdr agent attachments -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;;; Commentary:

;; Generic lifecycle ownership for herdr agent attachments.

;;; Code:

(require 'cl-lib)
(require 'herdr)

(defvar cera-session-keymap)
(declare-function cera-read "ext:cera"
                  (table &optional initial bounds source-face))
(declare-function cera-field-open-p "ext:cera" (&optional buffer))
(declare-function cera-accept "ext:cera" ())
(declare-function herdr-status-harness-glyph "herdr-status" (entry &optional property))
(defvar cera-input-prefix)

(cl-defstruct (herdr-agent-session
               (:constructor herdr-agent--make-session))
  key server terminal kind name requested-name agent-session project route workspace tab pane
  buffer attachment-process state ownership cleanup adapter adapter-state placeholder)

(defvar herdr-agent-harnesses
  '(("claude" :label "Claude Code"
     :arguments ((start) (continue "--continue")
                 (resume "--resume" :reference)
                 (branch "--resume" :reference "--fork-session"))
     :sessions herdr-agent-claude-sessions)
    ("codex" :label "Codex"
     :arguments ((start) (continue "resume" "--last")
                 (resume "resume" :reference)
                 (branch "fork" :reference))
     :sessions herdr-agent-codex-sessions)
    ("pi" :label "Pi"
     :arguments ((start) (continue "--continue")
                 (resume "--session" :reference)
                 (branch "--fork" :reference)))
    ("omp" :label "Oh My Pi"
     :arguments ((start) (continue "--continue")
                 (resume "--session" :reference)
                 (branch "--fork" :reference))))
  "Harness descriptors keyed by Herdr agent kind.
`:arguments' says how the harness starts, continues and resumes, and
how it branches a copy of a session under a new one, where it can;
`:sessions', where given, is a function of a directory returning the
sessions started there, newest first, as lists of the reference `resume'
takes, a title or nil, and the time the session was last written.")

(defun herdr-agent-register-harness (kind &rest properties)
  "Register KIND with descriptor PROPERTIES.
PROPERTIES must contain an `:arguments' action alist."
  (unless (and (stringp kind) (plist-member properties :arguments))
    (signal 'wrong-type-argument (list 'herdr-agent-harness kind properties)))
  (setq herdr-agent-harnesses
        (cons (cons kind properties)
              (cl-remove kind herdr-agent-harnesses :key #'car :test #'equal)))
  kind)

(defvar herdr-agent--sessions (make-hash-table :test #'equal)
  "Primary agent sessions keyed by server and terminal.")
(defvar herdr-agent--adapters nil
  "Registered adapters keyed by Herdr agent kind.")
(defvar herdr-agent--adapter-sessions
  (make-hash-table :test #'eq :weakness 'key)
  "Sessions that have captured an adapter.")

(defvar herdr-agent--buffers (make-hash-table :test #'eq)
  "Agent keys keyed by terminal buffers.")
(defvar herdr-agent--projects (make-hash-table :test #'equal)
  "Agent keys keyed by project roots.")
(defvar herdr-agent--panes (make-hash-table :test #'equal)
  "Terminal IDs keyed by server and pane.")
(defvar herdr-agent--placeholders nil
  "Placeholder names herdr.el holds, as conses of server and name.
A name is held from when it is chosen, before its session is registered,
until it comes off the agent.")
(defvar herdr-agent--subscriptions (make-hash-table :test #'equal)
  "Lifecycle subscription processes keyed by server.")

(defvar herdr-agent-event-functions nil
  "Functions called with server key, event type, and event data.")

(defvar herdr-agent-ready-functions nil
  "Functions called with an agent session started without waiting.
They run once herdr reports its agent ready for a prompt.")

(defmacro herdr-agent--with-server (server-key &rest body)
  "Evaluate BODY against SERVER-KEY."
  (declare (indent 1) (debug (form body)))
  `(let ((herdr-socket-path ,server-key)) ,@body))

(defun herdr-agent--canonical-server-key (server-key)
  "Return SERVER-KEY in canonical socket form."
  (herdr-agent--with-server server-key
    (herdr-server-key)))

(defun herdr-agent-find (server-key terminal-id)
  "Return the live session for SERVER-KEY and TERMINAL-ID."
  (gethash (cons (herdr-agent--canonical-server-key server-key) terminal-id)
           herdr-agent--sessions))

(defun herdr-agent--harness (kind &optional noerror)
  "Return KIND's harness descriptor, or nil when NOERROR permits it."
  (or (cdr (assoc kind herdr-agent-harnesses))
      (unless noerror
        (signal 'herdr-error (list (format "unsupported agent kind %s" kind))))))

(defun herdr-agent-set-adapter-state (session state)
  "Set opaque adapter STATE on Herdr SESSION and return STATE."
  (unless (herdr-agent-session-p session)
    (signal 'wrong-type-argument (list 'herdr-agent-session-p session)))
  (setf (herdr-agent-session-adapter-state session) state))

(defun herdr-agent-adapter (kind)
  "Return the adapter registered for agent KIND, or nil."
  (cdr (assoc kind herdr-agent--adapters)))

(defun herdr-agent-register-adapter (kind adapter)
  "Register ADAPTER for KIND and return KIND.
Registering the same ADAPTER again is idempotent."
  (unless (herdr-agent--harness kind t)
    (signal 'herdr-error (list (format "unsupported agent kind %s" kind))))
  (unless (functionp adapter)
    (signal 'wrong-type-argument (list 'functionp adapter)))
  (if-let* ((entry (assoc kind herdr-agent--adapters)))
      (unless (eq (cdr entry) adapter)
        (signal 'herdr-error
                (list (format "adapter already registered for agent kind %s" kind))))
    (push (cons kind adapter) herdr-agent--adapters))
  kind)

(defun herdr-agent--adapter-in-use-p (adapter)
  "Return non-nil when a non-stopped session has captured ADAPTER."
  (let (in-use)
    (maphash (lambda (session _value)
               (when (and (not (eq (herdr-agent-session-state session) 'stopped))
                          (eq (herdr-agent-session-adapter session) adapter))
                 (setq in-use t)))
             herdr-agent--adapter-sessions)
    (maphash (lambda (_key session)
               (when (and (not (eq (herdr-agent-session-state session) 'stopped))
                          (eq (herdr-agent-session-adapter session) adapter))
                 (setq in-use t)))
             herdr-agent--sessions)
    in-use))

(defun herdr-agent-unregister-adapter (kind adapter)
  "Unregister ADAPTER for KIND.
Return nil when KIND has no registered adapter."
  (when-let* ((entry (assoc kind herdr-agent--adapters)))
    (unless (eq (cdr entry) adapter)
      (signal 'herdr-error
              (list (format "different adapter registered for agent kind %s" kind))))
    (when (herdr-agent--adapter-in-use-p adapter)
      (signal 'herdr-error
              (list (format "adapter is in use for agent kind %s" kind))))
    (setq herdr-agent--adapters (delq entry herdr-agent--adapters))
    t))

(defun herdr-agent--kind (agent)
  "Return AGENT's supported kind."
  (let ((kind (alist-get 'agent agent)))
    (herdr-agent--harness kind)
    kind))

(defun herdr-agent--project (root)
  "Return ROOT in canonical form."
  (and root (directory-file-name (file-truename root))))

(defun herdr-agent--name-valid-p (name)
  "Return non-nil when NAME is valid for Herdr."
  (let ((case-fold-search nil))
    (and (stringp name)
         (string-match-p "\\`[a-z][a-z0-9_-]\\{0,31\\}\\'" name))))

(defun herdr-agent--blank-name-p (name)
  "Return non-nil when NAME needs an automatic name."
  (or (null name)
      (and (stringp name) (string-match-p "\\`[[:space:]]*\\'" name))))

(defun herdr-agent--occupied-names (server-key)
  "Return agent names occupied on SERVER-KEY."
  (herdr-agent--names-held server-key (alist-get 'agents (herdr-api-agent-list))))

(defun herdr-agent--names-held (server-key agents)
  "Return agent names occupied on SERVER-KEY, whose herdr reports AGENTS."
  (append
   (delq nil (mapcar (lambda (agent) (alist-get 'name agent)) agents))
   (let (names)
     (maphash (lambda (key session)
                (when (equal (car key) server-key)
                  (push (herdr-agent-session-name session) names)
                  (push (herdr-agent-session-requested-name session) names)))
              herdr-agent--sessions)
     names)))

(defun herdr-agent--checked-name (name)
  "Return NAME, or \"agent\" when NAME is blank.
Signal `user-error' when NAME is no valid Herdr agent name."
  (cond ((herdr-agent--blank-name-p name) "agent")
        ((herdr-agent--name-valid-p name) name)
        (t (user-error "Invalid Herdr agent name: %s" name))))

(defun herdr-agent--available-name-async (name server-key callback &optional errback)
  "Call CALLBACK with an unused valid NAME for SERVER-KEY, without waiting.
The name is the one `herdr-agent--available-name' returns.  ERRBACK is
called with the error instead when NAME is invalid or herdr cannot be
reached."
  (condition-case checked
      (herdr-agent--checked-name name)
    (user-error (when errback (funcall errback checked)))
    (:success
     (herdr-agent-list-async
      (lambda (agents)
        (funcall callback
                 (herdr-agent--free-name
                  checked (herdr-agent--names-held server-key agents))))
      errback server-key))))

(defun herdr-agent--available-name (name server-key)
  "Return an unused valid NAME for SERVER-KEY."
  (herdr-agent--free-name (herdr-agent--checked-name name)
                          (herdr-agent--occupied-names server-key)))

(defun herdr-agent--free-name (name occupied)
  "Return NAME, or NAME with the first numeric suffix not in OCCUPIED."
  (if (not (member name occupied))
      name
    (let ((suffix 2)
          candidate)
      (while (progn
               (setq candidate
                     (format "%s-%d"
                             (substring name 0 (min (length name)
                                                    (- 32 (length (number-to-string suffix)) 1)))
                             suffix))
               (setq suffix (1+ suffix))
               (member candidate occupied)))
      candidate)))

;;;; Naming

(defconst herdr-agent--name-limit 32
  "Longest agent name herdr accepts.")

(defcustom herdr-agent-name-stopwords
  '("a" "an" "and" "the" "for" "with" "from" "into" "of" "to" "in" "on"
    "feat" "feature" "fix" "chore" "refactor" "docs" "doc" "test" "tests"
    "wip" "branch" "branches" "change" "changes" "add" "adds" "update")
  "Words dropped from a terminal title before it becomes part of a name."
  :type '(repeat string)
  :group 'herdr)

(defcustom herdr-agent-name-title-words 2
  "How many words of an agent's terminal title its derived name carries."
  :type 'natnum
  :group 'herdr)

(defcustom herdr-agent-name-function #'herdr-agent-derive-name
  "Function returning the name offered to an agent that has none.
It is called with the agent's entry and answers a herdr agent name or a
title, whose slug is the name; the name is made unique on the agent's
server and offered as `herdr-agent-title-function' shows it."
  :type 'function
  :group 'herdr)

(defun herdr-agent--slug (string)
  "Return STRING as lowercase words joined by hyphens, or nil when empty."
  (when (stringp string)
    (let ((slug (string-trim
                 (replace-regexp-in-string "[^a-z0-9]+" "-" (downcase string))
                 "-+" "-+")))
      (unless (string-empty-p slug) slug))))

(defun herdr-agent--repository (directory)
  "Return the directory holding DIRECTORY's shared git directory, or nil.
That is `herdr-repository-root' of DIRECTORY as a directory name."
  (when-let* ((root (herdr-repository-root directory)))
    (file-name-as-directory root)))

(defun herdr-agent--repository-async (directory callback &optional errback)
  "Call CALLBACK with what `herdr-agent--repository' returns, without waiting.
DIRECTORY is passed on as that function takes it.  The repository root
is read through `herdr-repository-root-async', which runs git without
waiting; a root git does not answer within `herdr-request-timeout'
answers nil.  ERRBACK is called with the error instead when git cannot
be started."
  (herdr-repository-root-async
   directory
   (lambda (root) (funcall callback (and root (file-name-as-directory root))))
   errback))

(defun herdr-agent--project-slug (directory)
  "Return the slug of the repository DIRECTORY belongs to, or nil.
A linked worktree answers with the repository it was cut from rather than
with its own directory name."
  (when directory
    (if (herdr--same-directory-p directory "~")
        "home"
      (herdr-agent--slug
       (file-name-nondirectory
        (directory-file-name (or (herdr-agent--repository directory)
                                 directory)))))))

(defun herdr-agent--tail (title head)
  "Return the words of TITLE that follow HEAD in a name, or nil."
  (when-let* ((slug (herdr-agent--slug title)))
    (let ((room (- herdr-agent--name-limit (length head) 1))
          (seen (split-string head "-" t))
          (taken nil)
          (used 0))
      (catch 'full
        (dolist (word (split-string slug "-" t))
          (when (>= (length taken) herdr-agent-name-title-words)
            (throw 'full nil))
          (unless (or (member word herdr-agent-name-stopwords)
                      (member word seen)
                      (member word taken))
            (let ((cost (+ (length word) (if taken 1 0))))
              (when (> (+ used cost) room)
                (throw 'full nil))
              (push word taken)
              (setq used (+ used cost))))))
      (when taken (string-join (nreverse taken) "-")))))

(defun herdr-agent--lead (slug)
  "Return SLUG starting with a letter, as herdr requires."
  (if (string-match-p "\\`[a-z]" slug) slug (concat "a" slug)))

(defun herdr-agent-derive-name (entry)
  "Return an unused herdr agent name derived from ENTRY."
  (let* ((head (herdr-agent--lead
                (or (herdr-agent--project-slug (alist-get 'cwd entry))
                    (herdr-agent--slug (alist-get 'agent entry))
                    "agent")))
         (head (string-trim (substring head 0 (min (length head)
                                                   herdr-agent--name-limit))
                            "-+" "-+"))
         (tail (herdr-agent--tail (alist-get 'terminal_title_stripped entry)
                                  head)))
    (herdr-agent--available-name (if tail (concat head "-" tail) head)
                                 (herdr--entry-server entry))))

(defun herdr-agent-name-slug (string)
  "Return STRING as a herdr agent name, or nil when it holds no letter or digit.
A valid name is its own; anything else is lowercased, its runs of other
characters become hyphens, and it is cut at a word to herdr's length."
  (if (herdr-agent--name-valid-p string)
      string
    (when-let* ((slug (herdr-agent--slug string)))
      (let ((slug (herdr-agent--lead slug)))
        (if (<= (length slug) herdr-agent--name-limit)
            slug
          (let ((cut (substring slug 0 herdr-agent--name-limit)))
            (unless (eq (aref slug herdr-agent--name-limit) ?-)
              (setq cut (replace-regexp-in-string "-[^-]*\\'" "" cut)))
            (string-trim-right cut "-+")))))))

(defun herdr-agent-offered-name (entry)
  "Return the name `herdr-agent-name-function' offers ENTRY, made unique.
The function may answer a title; its slug is the name.  The name ENTRY
already has is its own, and is offered unchanged."
  (let ((name (herdr-agent-name-slug (funcall herdr-agent-name-function entry))))
    (if (and name (equal name (alist-get 'name entry)))
        name
      (herdr-agent--available-name name (herdr--entry-server entry)))))

(defun herdr-agent--register (session)
  "Register SESSION and its derived indexes."
  (let* ((server-key (herdr-agent--canonical-server-key (herdr-agent-session-server session)))
         (terminal (herdr-agent-session-terminal session))
         (key (cons server-key terminal))
         (project (herdr-agent--project (herdr-agent-session-project session)))
         (buffer (herdr-agent-session-buffer session))
         (pane (herdr-agent-session-pane session)))
    (setf (herdr-agent-session-server session) server-key
          (herdr-agent-session-key session) key
          (herdr-agent-session-project session) project)
    (puthash key session herdr-agent--sessions)
    (when project
      (puthash project (cons key (delete key (gethash project herdr-agent--projects)))
               herdr-agent--projects))
    (when buffer (puthash buffer key herdr-agent--buffers))
    (when pane
      (puthash (cons server-key pane) terminal herdr-agent--panes))
    session))

(defun herdr-agent--unregister (session)
  "Remove SESSION and its derived indexes."
  (let* ((key (herdr-agent-session-key session))
         (project (herdr-agent-session-project session))
         (buffer (herdr-agent-session-buffer session))
         (pane (herdr-agent-session-pane session))
         (keys (delete key (gethash project herdr-agent--projects))))
    (remhash key herdr-agent--sessions)
    (if keys
        (puthash project keys herdr-agent--projects)
      (remhash project herdr-agent--projects))
    (when buffer (remhash buffer herdr-agent--buffers))
    (when pane (remhash (cons (herdr-agent-session-server session) pane)
                        herdr-agent--panes))
    (setf (herdr-agent-session-state session) 'stopped)
    session))

(defun herdr-agent--run-adapter (session phase &optional context)
  "Run SESSION's adapter PHASE with optional CONTEXT."
  (let ((adapter
         (or (herdr-agent-session-adapter session)
             (cdr (assoc (herdr-agent-session-kind session)
                         herdr-agent--adapters)))))
    (when adapter
      (setf (herdr-agent-session-adapter session) adapter)
      (puthash session t herdr-agent--adapter-sessions)
      (funcall adapter session phase context))))

(defun herdr-agent--buffer-died ()
  "Clean the session whose attachment buffer is being killed."
  (when-let* ((key (gethash (current-buffer) herdr-agent--buffers))
              (session (gethash key herdr-agent--sessions)))
    (remhash (current-buffer) herdr-agent--buffers)
    (setf (herdr-agent-session-buffer session) nil)
    (herdr-agent-detach session)))

(defun herdr-agent-buffer-target (buffer)
  "Return the composite target of the herdr terminal BUFFER shows, or nil.
A session this Emacs started or adopted answers from the lifecycle
index; a terminal attached on its own answers from the identity
`herdr-claim-buffer' left on the buffer, which every attachment carries."
  (when (buffer-live-p buffer)
    (or (gethash buffer herdr-agent--buffers)
        (when-let* ((terminal (buffer-local-value 'herdr-terminal-id buffer))
                    (server (buffer-local-value 'herdr-terminal-server-key buffer)))
          (cons server terminal)))))

(defun herdr-agent--note-foreground (window)
  "Record WINDOW's agent as the most recently used one.
Runs from `window-state-change-functions' during redisplay, where the
current buffer is unrelated to WINDOW; only the selected window counts.
Getting WINDOW back after a minibuffer is not entering it: an agent
chosen in that minibuffer stays the most recent one."
  (when (and (eq window (selected-window))
             (or (not (eq (window-old-buffer window) (window-buffer window)))
                 (not (minibufferp (window-buffer (old-selected-window))))))
    (herdr--record-session-target
     (herdr-agent-buffer-target (window-buffer window)))))

(defun herdr-agent--watch-foreground (buffer)
  "Make selecting BUFFER's window mark the agent it shows as the foreground one.
Runs for every buffer that starts showing a herdr terminal, so an
attachment this Emacs never took up the lifecycle of counts too."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (add-hook 'window-state-change-functions
                #'herdr-agent--note-foreground nil t))))

(add-hook 'herdr-buffer-functions #'herdr-agent--watch-foreground)

(defun herdr-agent--watch-buffer (session)
  "Watch SESSION's attachment buffer."
  (when-let* ((buffer (herdr-agent-session-buffer session)))
    (with-current-buffer buffer
      (add-hook 'kill-buffer-hook #'herdr-agent--buffer-died nil t))))

(defun herdr-agent--watch-attachment (session)
  "Detach SESSION when its terminal attachment exits."
  (when-let* ((process (herdr-agent-session-attachment-process session)))
    (let ((sentinel (process-sentinel process)))
      (process-put process 'herdr-agent--backend-sentinel sentinel)
      (set-process-sentinel
       process
       (lambda (process event)
         (when-let* ((backend-sentinel
                      (process-get process 'herdr-agent--backend-sentinel)))
           (condition-case nil
               (funcall backend-sentinel process event)
             (error nil)))
         (unless (process-live-p process)
           (process-put process 'herdr-agent--died t)
           (unless (eq (herdr-agent-session-state session) 'starting)
             (herdr-agent-detach session))))))))

(defun herdr-agent--route (session)
  "Return the herdr session SESSION's terminal is reached through.
The server SESSION was found on is what holds its terminal, so that is
what names the route when the agent itself reported no session; only
a server no session answers for falls back to the scope in hand."
  (or (herdr-agent-session-route session)
      (herdr-session-for-socket (herdr-agent-session-server session))
      herdr-session))

(defun herdr-agent--session-label (session)
  "Return the label SESSION's buffer and workspace open under.
An agent launched without a name goes by its harness until it has one."
  (if (herdr-agent-session-placeholder session)
      (or (plist-get (herdr-agent--harness (herdr-agent-session-kind session) t)
                     :label)
          (herdr-agent-session-kind session))
    (herdr-agent-title (herdr-agent-session-name session))))

(defun herdr-agent--attach (session &optional display)
  "Attach SESSION's terminal and record its Emacs resources.
DISPLAY shows the buffer once attached."
  (let ((buffer
         (herdr-attach-terminal
          (herdr-agent-session-terminal session)
          :session (herdr-agent--route session)
          :label (herdr-agent--session-label session)
          :directory (herdr-agent-session-project session)
          :takeover herdr-attach-takeover :display display
          :agent (herdr-agent-session-kind session)
          :pane (herdr-agent-session-pane session))))
    (herdr-agent-claim-attachment session buffer (get-buffer-process buffer))))

(defun herdr-agent-claim-attachment (session buffer process)
  "Claim BUFFER and PROCESS as SESSION's terminal attachment."
  (unless (eq (herdr-agent-session-state session) 'starting)
    (when (and (processp process) (process-live-p process))
      (delete-process process))
    (when (buffer-live-p buffer)
      (kill-buffer buffer))
    (signal 'herdr-error (list "agent session is no longer starting")))
  (condition-case err
      (progn
        (unless (and (buffer-live-p buffer) (processp process) (process-live-p process))
          (signal 'herdr-error (list "terminal attachment did not return a buffer and process")))
        (herdr-claim-buffer buffer (herdr-agent-session-terminal session)
                            (herdr-agent--route session)
                            (herdr-agent-session-kind session))
        (setf (herdr-agent-session-buffer session) buffer
              (herdr-agent-session-attachment-process session) process)
        (herdr-agent--watch-attachment session)
        (unless (and (buffer-live-p buffer) (process-live-p process)
                     (not (process-get process 'herdr-agent--died)))
          (signal 'herdr-error (list "terminal attachment did not return a buffer and process")))
        (herdr-agent--register session)
        (herdr-agent--watch-buffer session)
        (unless (and (buffer-live-p buffer) (process-live-p process)
                     (eq (herdr-agent-session-state session) 'starting))
          (signal 'herdr-error (list "terminal attachment did not return a buffer and process")))
        (herdr-agent--run-adapter session :attached)
        (unless (and (buffer-live-p buffer) (process-live-p process)
                     (eq (herdr-agent-session-state session) 'starting))
          (signal 'herdr-error (list "terminal attachment did not return a buffer and process")))
        (setf (herdr-agent-session-ownership session) nil
              (herdr-agent-session-state session) 'attached)
        session)
    (error
     (herdr-agent--rollback session)
     (signal (car err) (cdr err)))))

(defun herdr-agent--live-session-p (session)
  "Return non-nil when SESSION can be reused."
  (and (memq (herdr-agent-session-state session) '(starting attached))
       (or (eq (herdr-agent-session-state session) 'starting)
           (buffer-live-p (herdr-agent-session-buffer session)))))

(defun herdr-agent--apply-agent (session agent server-key)
  "Set SESSION identity from AGENT on SERVER-KEY."
  (let ((terminal (alist-get 'terminal_id agent))
        (server-key (herdr-agent--canonical-server-key server-key)))
    (unless terminal
      (signal 'herdr-error (list "agent has no terminal_id")))
    (setf (herdr-agent-session-key session) (cons server-key terminal)
          (herdr-agent-session-server session) server-key
          (herdr-agent-session-terminal session) terminal
          (herdr-agent-session-kind session) (herdr-agent--kind agent)
          (herdr-agent-session-name session) (or (alist-get 'name agent) terminal)
          (herdr-agent-session-agent-session session) (alist-get 'agent_session agent)
          (herdr-agent-session-project session) (herdr-agent--project (herdr-entry-directory agent))
          (herdr-agent-session-route session) (or (alist-get 'session agent)
                                                  (herdr-agent-session-route session))
          (herdr-agent-session-workspace session) (alist-get 'workspace_id agent)
          (herdr-agent-session-tab session) (alist-get 'tab_id agent)
          (herdr-agent-session-pane session) (alist-get 'pane_id agent))
    session))

(defun herdr-agent--subscribe-if-live (server-key)
  "Subscribe SERVER-KEY when it is available."
  (condition-case err
      (herdr-agent-subscribe server-key)
    (herdr-error
     (unless (or (string-prefix-p "no herdr socket" (cadr err))
                 (string-prefix-p "cannot reach herdr" (cadr err)))
       (signal (car err) (cdr err))))))

(defun herdr-agent--subscribe-before-start (server-key)
  "Subscribe SERVER-KEY before creating startup resources."
  (herdr-agent-subscribe server-key))

(cl-defun herdr-agent-adopt (agent &key session server-key (attach t) (display t))
  "Adopt AGENT on SESSION, optionally deferring ATTACH.
SESSION defaults to AGENT's session.  SERVER-KEY supports legacy callers
without a session; session routing takes precedence.
DISPLAY shows the attached buffer; nil keeps adoption driven by
events from replacing whatever terminal is on screen."
  (let* ((route (or session (alist-get 'session agent)))
         (agent (if route (cons (cons 'session route) agent) agent))
         (server-key (herdr-agent--canonical-server-key
                      (if route (herdr-session-socket route)
                        (or server-key (alist-get 'server_key agent) (herdr-server-key)))))
         (terminal (alist-get 'terminal_id agent)))
    (unless terminal
      (signal 'herdr-error (list "agent has no terminal_id")))
    (let ((existing (herdr-agent-find server-key terminal)))
      (herdr-agent--subscribe-if-live server-key)
      (when (and existing (not (herdr-agent--live-session-p existing)))
        (herdr-agent-detach existing)
        (when (not (eq (herdr-agent-session-state existing) 'stopped))
          (signal 'herdr-error (list "agent cleanup is still pending")))
        (setq existing nil))
      (if existing
          (progn
            (herdr-agent--run-adapter existing :adopted agent)
            existing)
        (let ((session
               (herdr-agent--make-session
                :state 'starting)))
          (herdr-agent--apply-agent session agent server-key)
          (unless attach
            (herdr-agent--register session))
          (condition-case err
              (progn
                (herdr-agent--run-adapter session :adopted agent)
                (when attach (herdr-agent--attach session display))
                (when attach
                  (setf (herdr-agent-session-state session) 'attached
                        (herdr-agent-session-ownership session) nil))
                session)
            (error
             (herdr-agent--rollback session)
             (signal (car err) (cdr err)))))))))

(defun herdr-agent--request-target (_server-key terminal-id)
  "Return a Herdr agent target for TERMINAL-ID."
  terminal-id)

(defun herdr-agent--refresh-session (session agent server-key)
  "Refresh SESSION from AGENT on SERVER-KEY."
  (let* ((key (herdr-agent-session-key session))
         (project (herdr-agent-session-project session))
         (pane (herdr-agent-session-pane session))
         (keys (delete key (gethash project herdr-agent--projects))))
    (remhash key herdr-agent--sessions)
    (if keys
        (puthash project keys herdr-agent--projects)
      (remhash project herdr-agent--projects))
    (when pane
      (remhash (cons (herdr-agent-session-server session) pane)
               herdr-agent--panes))
    (herdr-agent--apply-agent session agent server-key)
    (herdr-agent--register session)))

(defun herdr-agent--fresh-agent (server-key terminal-id)
  "Return TERMINAL-ID's fresh agent record on SERVER-KEY."
  (herdr-agent--with-server server-key
    (cl-find terminal-id (alist-get 'agents (herdr-api-agent-list))
             :key (lambda (agent) (alist-get 'terminal_id agent)) :test #'equal)))

(defun herdr-agent--call-with-request-target (server-key terminal-id function)
  "Call FUNCTION with a compatible Herdr target for SERVER-KEY and TERMINAL-ID."
  (condition-case err
      (funcall function (herdr-agent--request-target server-key terminal-id))
    (herdr-api-error
     (if (equal (nth 1 err) "agent_not_found")
         (if-let* ((agent (herdr-agent--fresh-agent server-key terminal-id)))
             (let ((session (herdr-agent-find server-key terminal-id))
                   (last-error err)
                   result)
               (when session
                 (herdr-agent--refresh-session session agent server-key))
               (catch 'done
                 (dolist (target (delq nil (list (alist-get 'pane_id agent)
                                                 (alist-get 'name agent))))
                   (condition-case retry-error
                       (throw 'done (setq result (funcall function target)))
                     (herdr-api-error
                      (setq last-error retry-error))))
                 (signal (car last-error) (cdr last-error)))
               result)
           (signal (car err) (cdr err)))
       (signal (car err) (cdr err))))))

(defun herdr-agent--interactive-ready-p (agent)
  "Return non-nil when AGENT can accept interactive input."
  (or (alist-get 'interactive_ready agent)
      (and (alist-get 'agent agent)
           (equal (alist-get 'agent_status agent) "idle"))))

(defun herdr-agent--ready-agent (agent server-key timeout-ms)
  "Return AGENT after it becomes interactive-ready on SERVER-KEY within TIMEOUT-MS."
  (let ((terminal (alist-get 'terminal_id agent))
        (deadline (+ (float-time) (/ timeout-ms 1000.0))))
    (unless terminal
      (signal 'herdr-error (list "agent.start did not return a terminal_id")))
    (while (not (herdr-agent--interactive-ready-p agent))
      (when (>= (float-time) deadline)
        (signal 'herdr-error (list "agent did not become interactive-ready")))
      (setq agent
            (condition-case err
                (or (alist-get 'agent
                               (herdr-agent--call-with-request-target
                                server-key terminal #'herdr-api-agent-get))
                    (signal 'herdr-error
                            (list "agent.get did not return an agent")))
              (herdr-api-error
               (if (equal (cadr err) "agent_not_found")
                   agent
                 (signal (car err) (cdr err))))))
      (unless (herdr-agent--interactive-ready-p agent)
        (sleep-for 0.1)))
    agent))

(defun herdr-agent--start-agent (kind name pane-id args timeout-ms)
  "Start KIND named NAME in PANE-ID with ARGS within TIMEOUT-MS."
  (let ((deadline (+ (float-time) (/ (or timeout-ms 30000) 1000.0))))
    (catch 'started
      (while t
        (condition-case err
            (throw 'started
                   (if timeout-ms
                       (herdr-api-agent-start kind name pane-id
                                              :args args :timeout-ms timeout-ms)
                     (herdr-api-agent-start kind name pane-id :args args)))
          (herdr-api-error
           (unless (and (equal (cadr err) "agent_pane_busy")
                        (< (float-time) deadline))
             (signal (car err) (cdr err)))
           (sleep-for 0.1)))))))

(cl-defun herdr-agent-start-in-pane
    (kind name pane &key server-key args (attach t) session timeout-ms (wait t))
  "Start KIND named NAME in PANE on SERVER-KEY.
ARGS, ATTACH, SESSION, and TIMEOUT-MS control startup.  WAIT nil returns
once the agent is started and attached, without holding Emacs until
herdr reports it ready; its record is taken up when it is."
  (let* ((server-key (herdr-agent--canonical-server-key
                      (or server-key (herdr-server-key))))
         (start-timeout-ms (or timeout-ms 30000))
         (pane-id (alist-get 'pane_id pane))
         (session (or session
                      (herdr-agent--make-session
                       :server server-key :kind kind :name name :pane pane-id
                       :workspace (alist-get 'workspace_id pane)
                       :tab (alist-get 'tab_id pane) :state 'starting))))
    (herdr-agent--subscribe-before-start server-key)
    (condition-case err
        (let* ((result (herdr-agent--with-server server-key
                         (herdr-agent--start-agent kind name pane-id args timeout-ms)))
               (agent (alist-get 'agent result)))
          (unless agent (signal 'herdr-error (list "agent.start did not return an agent")))
          (herdr-agent--apply-agent
           session
           (cond (wait
                  (herdr-agent--with-server server-key
                    (herdr-agent--ready-agent agent server-key start-timeout-ms)))
                 ((alist-get 'agent agent) agent)
                 (t (cons (cons 'agent kind) agent)))
           server-key)
          (unless attach
            (herdr-agent--register session))
          (when attach (herdr-agent--attach session t))
          (unless attach
            (herdr-agent--run-adapter session :attached))
          (setf (herdr-agent-session-state session) 'attached
                (herdr-agent-session-ownership session) nil)
          (when (or (not wait)
                    (and (herdr-agent-session-placeholder session)
                         (not (herdr-agent--drop-placeholder session))))
            (herdr-agent--refresh-when-ready
             session (+ (float-time) (/ start-timeout-ms 1000.0))))
          session)
      (error
       (herdr-agent--rollback session)
       (signal (car err) (cdr err))))))

(defun herdr-agent--refresh-when-ready (session deadline)
  "Take up SESSION's agent record once herdr reports it ready, by DEADLINE.
A placeholder name comes off then as well, and is tried again on the
next look while herdr refuses it.  Each look asks herdr without waiting
for its answer and is scheduled after the last one is answered, so none
holds Emacs and none overlaps the next.  A session no longer attached is
let go."
  (run-with-timer
   0.1 nil
   (lambda ()
     (when (herdr-agent--awaiting-ready-p session deadline)
       (let ((server-key (herdr-agent-session-server session))
             (again (lambda (&rest _)
                      (herdr-agent--refresh-when-ready session deadline))))
         (herdr-agent--with-server server-key
           (herdr-request-async
            "agent.get" `((target . ,(herdr-agent--poll-target session)))
            (lambda (result)
              (let ((agent (alist-get 'agent result)))
                (cond ((not (herdr-agent--awaiting-ready-p session deadline)))
                      ((not (and agent (herdr-agent--interactive-ready-p agent)))
                       (funcall again))
                      ((not (herdr-agent-session-placeholder session))
                       (herdr-agent--refresh-session session agent server-key)
                       (run-hook-with-args 'herdr-agent-ready-functions session))
                      (t
                       (herdr-agent--with-server server-key
                         (herdr-request-async
                          "agent.rename" `((target . ,(herdr-agent--poll-target session)))
                          (lambda (result)
                            (if-let* ((agent (alist-get 'agent result)))
                                (progn
                                  (herdr-agent--placeholder-dropped session agent server-key)
                                  (run-hook-with-args 'herdr-agent-ready-functions session))
                              (funcall again)))
                          again))))))
            again)))))))

(defun herdr-agent--awaiting-ready-p (session deadline)
  "Return non-nil while SESSION is attached and DEADLINE has not passed."
  (and (eq (herdr-agent-session-state session) 'attached)
       (< (float-time) deadline)))

(defun herdr-agent--poll-target (session)
  "Return the target herdr finds SESSION's agent by while it starts.
Herdr answers for a starting agent by its pane before its terminal."
  (or (herdr-agent-session-pane session)
      (herdr-agent-session-terminal session)))

(defun herdr-agent--placeholder-dropped (session agent server-key)
  "Record that SESSION's agent on SERVER-KEY shed its placeholder as AGENT."
  (setf (herdr-agent-session-placeholder session) nil
        herdr-agent--placeholders
        (delete (cons server-key (herdr-agent-session-requested-name session))
                herdr-agent--placeholders))
  (herdr-agent--refresh-session session agent server-key))

(defun herdr-agent--drop-placeholder (session)
  "Take the name herdr.el gave SESSION's agent off it and return the agent.
Herdr names every agent it starts, so one started without a name is
given a placeholder to launch under.  Once it is gone the agent goes by
its terminal's title, as one started in herdr itself does.  Answers nil
when SESSION has no placeholder or herdr will not let go of it yet."
  (when (herdr-agent-session-placeholder session)
    (let ((server-key (herdr-agent-session-server session)))
      (when-let* ((agent (ignore-error herdr-error
                           (herdr-agent--with-server server-key
                             (alist-get 'agent
                                        (herdr-agent--call-with-request-target
                                         server-key (herdr-agent-session-terminal session)
                                         #'herdr-api-agent-rename))))))
        (herdr-agent--placeholder-dropped session agent server-key)
        agent))))

(defun herdr-agent--workspace-empty-p (workspace-id)
  "Return non-nil when WORKSPACE-ID has no tabs or panes."
  (when-let* ((workspace
               (cl-find workspace-id
                        (alist-get 'workspaces (herdr-api-workspace-list))
                        :key (lambda (item) (alist-get 'workspace_id item))
                        :test #'equal)))
    (and (zerop (or (alist-get 'tab_count workspace) 1))
         (zerop (or (alist-get 'pane_count workspace) 1)))))

(defun herdr-agent--cleanup-ownership (session)
  "Clean SESSION's transaction-owned startup resources."
  (let ((ownership (herdr-agent-session-ownership session))
        (had-tab (plist-get (herdr-agent-session-ownership session) :tab))
        errors)
    (when-let* ((tab (plist-get ownership :tab)))
      (condition-case err
          (progn
            (herdr-api-tab-close tab)
            (setf (plist-get ownership :tab) nil))
        (error (push err errors))))
    (when (and (not (plist-get ownership :tab))
               (plist-get ownership :workspace))
      (let ((workspace (plist-get ownership :workspace)))
        (condition-case err
            (if (herdr-agent--workspace-empty-p workspace)
                (progn
                  (herdr-api-workspace-close workspace)
                  (setf (plist-get ownership :workspace) nil))
              (unless had-tab
                (setf (plist-get ownership :workspace) nil)))
          (error (push err errors)))))
    (setf (herdr-agent-session-ownership session)
          (and (or (plist-get ownership :tab) (plist-get ownership :workspace)) ownership))
    errors))

(defun herdr-agent--rollback (session)
  "Clean SESSION's transaction-owned startup resources."
  (if (plist-get (herdr-agent-session-ownership session) :preterminal)
      (setf (herdr-agent-session-state session) 'detaching
            (herdr-agent-session-cleanup session)
            (or (herdr-agent-session-cleanup session) '(preterminal)))
    (unless (eq (herdr-agent-session-state session) 'detaching)
      (herdr-agent-detach session)))
  (when (and (eq (herdr-agent-session-state session) 'detaching)
             (or (herdr-agent-session-cleanup session)
                 (herdr-agent-session-ownership session)))
    (herdr-agent--register session))
  session)

(defcustom herdr-agent-placement 'workspace
  "Where an agent started from Emacs opens in herdr.
`workspace' gives it a workspace of its own, labelled after the agent;
`tab' opens it as a tab in the project's workspace, creating that
workspace for the first."
  :type '(choice (const :tag "A workspace of its own" workspace)
                 (const :tag "A tab in the project's workspace" tab))
  :group 'herdr-agent)

(cl-defun herdr-agent-start-session
    (kind name &key server-key project-root workspace args (attach t) timeout-ms
          (wait t))
  "Start KIND named NAME on SERVER-KEY for PROJECT-ROOT in WORKSPACE with ARGS.
ATTACH controls terminal attachment; TIMEOUT-MS limits startup; WAIT nil
returns without waiting for the agent to be ready, as in
`herdr-agent-start-in-pane'."
  (let* ((project-root (or project-root
                           (funcall herdr-project-root-function)
                           default-directory))
         (project-session (and (not server-key) (herdr-session-for project-root)))
         (server-key (if server-key
                         (herdr-agent--canonical-server-key server-key)
                       (herdr-with-session project-session
                         (herdr-agent--canonical-server-key (herdr-server-key))))))
    (herdr-with-session project-session
      (unless (or (herdr-agent--blank-name-p name)
                  (herdr-agent--name-valid-p name))
        (user-error "Invalid Herdr agent name: %s" name))
      (herdr-agent--with-server server-key
        (herdr-start-server-if-needed)
        (when-let* ((existing (herdr-agent-find server-key nil)))
          (herdr-agent-detach existing)
          (unless (eq (herdr-agent-session-state existing) 'stopped)
            (signal 'herdr-error (list "agent cleanup is still pending"))))
        (herdr-agent--subscribe-before-start server-key)
        (let* ((placeholder (herdr-agent--blank-name-p name))
               (name (herdr-agent--available-name name server-key))
               (_ (when placeholder
                    (push (cons server-key name) herdr-agent--placeholders)))
               (session (herdr-agent--make-session
                         :server server-key :kind kind :name name :requested-name name
                         :placeholder placeholder
                         :project (herdr-agent--project project-root) :state 'starting)))
          (condition-case err
              (let* ((env (herdr-agent--run-adapter session :prepare))
                     (args (or (herdr-agent--run-adapter session :arguments args)
                               args))
                     (fresh (eq herdr-agent-placement 'workspace))
                     (workspace (or workspace
                                    (if fresh
                                        (herdr-agent--session-label session)
                                      (herdr-workspace-label project-root))))
                     (existing (and (not fresh) (herdr-workspace-id workspace)))
                     (created
                      (let ((herdr--open-tab-cleanup-failed-function
                             (lambda (created)
                               (let ((tab (alist-get 'tab created))
                                     (pane (alist-get 'root_pane created)))
                                 (setf (herdr-agent-session-workspace session)
                                       (or (alist-get 'workspace_id (alist-get 'workspace created))
                                           (alist-get 'workspace_id pane))
                                       (herdr-agent-session-tab session) (alist-get 'tab_id tab)
                                       (herdr-agent-session-pane session) (alist-get 'pane_id pane)
                                       (herdr-agent-session-ownership session)
                                       (list :tab (alist-get 'tab_id tab)
                                             :workspace (herdr-agent-session-workspace session)
                                             :preterminal t))
                                 (unless (herdr-agent-session-cleanup session)
                                   (condition-case err
                                       (progn
                                         (herdr-agent--run-adapter session :detach)
                                         (setf (herdr-agent-session-cleanup session)
                                               '(:adapter-detached)))
                                     (error
                                      (setf (herdr-agent-session-state session) 'detaching
                                            (herdr-agent-session-cleanup session) (list err)))))
                                 (unless (memq :preterminal (herdr-agent-session-cleanup session))
                                   (setf (herdr-agent-session-cleanup session)
                                         (cons :preterminal
                                               (herdr-agent-session-cleanup session)))))))
                            (workspace-close (symbol-function 'herdr-api-workspace-close)))
                        (cl-letf (((symbol-function 'herdr-api-workspace-close)
                                   (lambda (&rest arguments)
                                     (unless (herdr-agent-session-cleanup session)
                                       (condition-case err
                                           (progn
                                             (herdr-agent--run-adapter session :detach)
                                             (setf (herdr-agent-session-cleanup session)
                                                   '(:adapter-detached)))
                                         (error
                                          (setf (herdr-agent-session-state session) 'detaching
                                                (herdr-agent-session-cleanup session) (list err)))))
                                     (apply workspace-close arguments))))
                          (herdr-open-tab :cwd project-root :label (unless placeholder name)
                                          :workspace workspace :env env
                                          :fresh fresh))))
                     (tab (alist-get 'tab created))
                     (pane (alist-get 'root_pane created))
                     (workspace-id (or existing (alist-get 'workspace_id (alist-get 'workspace created))
                                       (alist-get 'workspace_id pane))))
                (setf (herdr-agent-session-workspace session) workspace-id
                      (herdr-agent-session-tab session) (alist-get 'tab_id tab)
                      (herdr-agent-session-pane session) (alist-get 'pane_id pane)
                      (herdr-agent-session-ownership session)
                      (list :tab (alist-get 'tab_id tab)
                            :workspace (and (not existing) workspace-id)))
                (herdr-agent-start-in-pane kind name pane :server-key server-key
                                           :args args :attach attach :session session
                                           :timeout-ms timeout-ms :wait wait))
            (error
             (herdr-agent--rollback session)
             (signal (car err) (cdr err)))))))))

(defun herdr-agent-attach-entry (entry)
  "Attach supported agent ENTRY through the generic lifecycle root."
  (when (and (herdr-agent--harness (alist-get 'agent entry) t)
             (alist-get 'terminal_id entry))
    (herdr-agent-session-buffer
     (herdr-agent-adopt entry :session (or (alist-get 'session entry) herdr-session)))))

(defun herdr-agent--pane (data)
  "Return pane data carried by DATA."
  (or (alist-get 'pane data) data))

(defun herdr-agent--index-pane (server-key pane)
  "Update SERVER-KEY's pane mapping from PANE."
  (let ((server-key (herdr-agent--canonical-server-key server-key)))
    (when-let* ((pane-id (alist-get 'pane_id pane))
                (terminal (alist-get 'terminal_id pane)))
      (puthash (cons server-key pane-id) terminal herdr-agent--panes)
      (when-let* ((session (herdr-agent-find server-key terminal)))
        (setf (herdr-agent-session-pane session) pane-id
              (herdr-agent-session-workspace session) (alist-get 'workspace_id pane)
              (herdr-agent-session-tab session) (alist-get 'tab_id pane)))
      terminal)))

(defun herdr-agent--release-pane (server-key pane-id)
  "Detach the session currently mapped to PANE-ID on SERVER-KEY."
  (let* ((server-key (herdr-agent--canonical-server-key server-key))
         (key (cons server-key pane-id))
         (terminal (gethash key herdr-agent--panes))
         (session (and terminal (herdr-agent-find server-key terminal))))
    (if session
        (progn
          (herdr-agent-detach session)
          (when (eq (herdr-agent-session-state session) 'stopped)
            (remhash key herdr-agent--panes)))
      (remhash key herdr-agent--panes))))

(defun herdr-agent--handle-event (server-key type data)
  "Apply TYPE's event DATA to SERVER-KEY's indexes."
  (setq server-key (herdr-agent--canonical-server-key server-key))
  (pcase type
    ((or "pane.created" "pane.updated" "pane.moved")
     (when (equal type "pane.moved")
       (when-let* ((previous (alist-get 'previous_pane_id data)))
         (remhash (cons server-key previous) herdr-agent--panes)))
     (herdr-agent--index-pane server-key (herdr-agent--pane data)))
    ("pane.agent_detected"
     (when (alist-get 'released data)
       (herdr-agent--release-pane server-key (alist-get 'pane_id data))))
    ((or "pane.exited" "pane.closed")
     (herdr-agent--release-pane server-key (alist-get 'pane_id data))))
  (run-hook-with-args 'herdr-agent-event-functions server-key type data))

(defconst herdr-agent--event-types
  '("pane.created" "pane.agent_detected" "pane.exited" "pane.closed"
    "pane.updated" "pane.moved")
  "Pane lifecycle events `herdr-agent-subscribe' subscribes to.")

(defun herdr-agent-subscribe (server-key)
  "Subscribe SERVER-KEY to generic agent lifecycle events."
  (let* ((server-key (herdr-agent--canonical-server-key server-key))
         (cached (gethash server-key herdr-agent--subscriptions)))
    (if (and (= (length cached) (length herdr-agent--event-types))
             (cl-every (lambda (process)
                         (and (processp process) (process-live-p process)))
                       cached))
        cached
      (dolist (process cached)
        (when (and (processp process) (process-live-p process))
          (delete-process process)))
      (remhash server-key herdr-agent--subscriptions)
      (let (candidates)
        (condition-case err
            (progn
              (dolist (type herdr-agent--event-types)
                (let ((process
                       (herdr-agent--with-server server-key
                         (herdr-subscribe
                          (list type)
                          (lambda (data)
                            (herdr-agent--handle-event server-key type data))
                          (lambda () (herdr-agent--server-lost server-key))))))
                  (unless (and (processp process) (process-live-p process))
                    (signal 'herdr-error (list "subscription did not return a live process")))
                  (push process candidates)))
              (setq candidates (nreverse candidates))
              (unless (cl-every (lambda (process)
                                  (and (processp process) (process-live-p process)))
                                candidates)
                (signal 'herdr-error (list "subscription batch contains a dead process")))
              (puthash server-key candidates herdr-agent--subscriptions)
              (herdr-agent--with-server server-key
                (herdr-request-async
                 "pane.list" nil
                 (lambda (result)
                   (dolist (pane (alist-get 'panes result))
                     (herdr-agent--index-pane server-key pane)))
                 #'ignore))
              candidates)
          (error
           (dolist (process candidates)
             (when (and (processp process) (process-live-p process))
               (delete-process process)))
           (if (eq (car err) 'herdr-error)
               (signal (car err) (cdr err))
             (signal 'herdr-error (list (error-message-string err))))))))))

;;;; Handoffs

(defcustom herdr-handoff-timeout 30
  "Seconds a herdr server that went away has to come back.
A live handoff replaces a server in well under a second.  For this long
after a server ends its subscriptions, Emacs waits for one to answer on
the same socket and carries its terminals over to it."
  :type 'number
  :group 'herdr)

(defvar herdr-agent-handoff-functions nil
  "Functions called with a server key and the terminals it renumbered.
They run once a server that went away answers again.  The renames are
an alist from each old terminal id to its new one, empty when the
server kept them.")

(defvar herdr-agent--handoffs (make-hash-table :test #'equal)
  "Timers waiting for a server that went away, keyed by server.")

(defun herdr-agent--index-panes (server-key)
  "Index every pane SERVER-KEY reports."
  (dolist (pane (alist-get 'panes (herdr-agent--with-server server-key
                                    (herdr-api-pane-list))))
    (herdr-agent--index-pane server-key pane)))

(defun herdr-agent--server-panes (server-key)
  "Return SERVER-KEY's indexed panes as an alist of pane to terminal."
  (let (panes)
    (maphash (lambda (key terminal)
               (when (equal (car key) server-key)
                 (push (cons (cdr key) terminal) panes)))
             herdr-agent--panes)
    panes))

(defun herdr-agent--installed-executable ()
  "Return the herdr binary installed now, its symlinks resolved, or nil.
`bin/herdr-yield' stands in for the herdr it runs."
  (when-let* ((program (if (equal (file-name-nondirectory herdr-executable)
                                  "herdr-yield")
                           (or (getenv "HERDR_YIELD_BIN") "herdr")
                         herdr-executable))
              (found (executable-find program)))
    (file-truename found)))

(defun herdr-agent--server-lost (server-key)
  "Wait for a server to answer on SERVER-KEY again, then carry its terminals over.
The panes indexed now are what the terminals are found by afterwards.
Gives up after `herdr-handoff-timeout' seconds."
  (let ((server-key (herdr-agent--canonical-server-key server-key)))
    (unless (gethash server-key herdr-agent--handoffs)
      (let ((deadline (+ (float-time) herdr-handoff-timeout))
            (panes (herdr-agent--server-panes server-key))
            (asking nil)
            (timer nil))
        (setq timer
              (run-with-timer
               0.1 0.25
               (lambda ()
                 (cond
                  ((> (float-time) deadline)
                   (cancel-timer timer)
                   (remhash server-key herdr-agent--handoffs))
                  ((not asking)
                   (setq asking t)
                   (herdr-agent--with-server server-key
                     (herdr-request-async
                      "ping" nil
                      (lambda (_)
                        (when (eq (gethash server-key herdr-agent--handoffs) timer)
                          (cancel-timer timer)
                          (remhash server-key herdr-agent--handoffs)
                          (herdr-agent--server-back server-key panes)))
                      (lambda (_) (setq asking nil))
                      1)))))))
        (puthash server-key timer herdr-agent--handoffs)))))

(defun herdr-agent--server-back (server-key panes)
  "Carry SERVER-KEY's terminals over from PANES, its panes before it went away.
PANES is an alist of pane to terminal; a pane answering with another
terminal now is one a live handoff renumbered."
  (condition-case err
      (let ((current (alist-get 'panes (herdr-agent--with-server server-key
                                         (herdr-api-pane-list))))
            renames)
        (dolist (pane current)
          (let ((old (cdr (assoc (alist-get 'pane_id pane) panes)))
                (new (alist-get 'terminal_id pane)))
            (when (and old new (not (equal old new)))
              (push (cons old new) renames))))
        (herdr-agent--rename-terminals server-key renames)
        (dolist (pane panes)
          (remhash (cons server-key (car pane)) herdr-agent--panes))
        (dolist (pane current)
          (herdr-agent--index-pane server-key pane))
        (herdr-agent--subscribe-if-live server-key)
        (run-hook-with-args 'herdr-agent-handoff-functions server-key renames))
    (herdr-error
     (message "herdr: lost %s: %s"
              (abbreviate-file-name server-key) (error-message-string err)))))

(defun herdr-agent--rename-terminals (server-key renames)
  "Move SERVER-KEY's sessions and buffers to the terminal ids in RENAMES.
RENAMES is an alist from each old terminal id to its new one."
  (let (moved)
    (maphash (lambda (key session)
               (when-let* (((equal (car key) server-key))
                           (new (cdr (assoc (cdr key) renames))))
                 (push (cons session new) moved)))
             herdr-agent--sessions)
    (pcase-dolist (`(,session . ,new) moved)
      (let ((old (herdr-agent-session-key session))
            (project (herdr-agent-session-project session)))
        (remhash old herdr-agent--sessions)
        (when project
          (puthash project (delete old (gethash project herdr-agent--projects))
                   herdr-agent--projects))
        (setf (herdr-agent-session-terminal session) new)
        (herdr-agent--register session))))
  (herdr-retarget-terminals server-key renames))

;;;###autoload
(defun herdr-restart-server (&optional session)
  "Replace SESSION's herdr server with a fresh one, keeping its panes running.
herdr hands every pane's process over to a server started from the
herdr installed now, so a restart picks up an update without ending an
agent, and attachments reconnect to their panes.  SESSION defaults to
the session in scope; it is read when more than one session runs, or
with \\[universal-argument]."
  (interactive
   (list (when (or current-prefix-arg
                   (cdr (seq-filter (lambda (record) (alist-get 'running record))
                                    (ignore-error herdr-error (herdr-session-list)))))
           (herdr-read-session "Restart herdr session" herdr-session
                               (lambda (record) (alist-get 'running record))))))
  (herdr-with-session session
    (let ((server (herdr-server-key))
          (name (or (herdr-session-name) "default")))
      (herdr-agent--index-panes server)
      (herdr-request-async
       "server.live_handoff"
       (herdr--params `((import_exe . ,(herdr-agent--installed-executable))))
       (lambda (_) (herdr-agent--server-lost server))
       (lambda (err)
         (message "herdr: restarting %s failed: %s" name (error-message-string err)))
       herdr-handoff-timeout))))

;;;###autoload
(defun herdr-session-restart (session)
  "Replace running SESSION's herdr server, read, as `herdr-restart-server' does."
  (interactive
   (list (herdr-read-session "Restart herdr session" herdr-session
                             (lambda (record) (alist-get 'running record)))))
  (herdr-restart-server session))

;;;###autoload
(defun herdr-update ()
  "Update herdr and hand every running server over to the new release.
`herdr update --handoff' runs in a buffer that takes its questions.
Panes keep their processes, and attachments reconnect to them once
their server answers again."
  (interactive)
  (let ((servers (seq-filter (lambda (server)
                               (condition-case nil
                                   (progn (herdr-agent--index-panes server) t)
                                 (herdr-error nil)))
                             (delete-dups (mapcar #'herdr-session-server-key
                                                  (herdr-all-sessions)))))
        (buffer (get-buffer-create "*herdr-update*")))
    (when (get-buffer-process buffer)
      (user-error "Already updating herdr"))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)) (erase-buffer)))
    (let ((process (get-buffer-process
                    (make-comint-in-buffer "herdr-update" buffer herdr-executable nil
                                           "update" "--handoff"))))
      (add-function :after (process-sentinel process)
                    (lambda (process _event)
                      (unless (process-live-p process)
                        (mapc #'herdr-agent--server-lost servers)
                        (unless (zerop (process-exit-status process))
                          (message "herdr: update failed; see %s"
                                   (buffer-name buffer)))))))
    (pop-to-buffer buffer)))

(defun herdr-agent-detach (session)
  "Detach SESSION's Emacs resources without terminating its herdr pane."
  (unless (eq (herdr-agent-session-state session) 'stopped)
    (setf (herdr-agent-session-state session) 'detaching)
    (when-let* ((buffer (herdr-agent-session-buffer session))
                ((buffer-live-p buffer)))
      (with-current-buffer buffer (herdr--terminal-closing)))
    (herdr-agent--with-server (herdr-agent-session-server session)
      (let (errors adapter-detached)
        (setq errors (herdr-agent--cleanup-ownership session))
        (condition-case _err
            (unless (memq :adapter-detached (herdr-agent-session-cleanup session))
              (herdr-agent--run-adapter session :detach)
              (setq adapter-detached t))
          (error (push 'adapter errors)))
        (when-let* ((process (herdr-agent-session-attachment-process session)))
          (condition-case err
              (progn
                (set-process-sentinel process (process-get process 'herdr-agent--backend-sentinel))
                (when (process-live-p process) (delete-process process))
                (setf (herdr-agent-session-attachment-process session) nil))
            (error (push err errors))))
        (when-let* ((buffer (herdr-agent-session-buffer session)))
          (condition-case err
              (progn
                (with-current-buffer buffer
                  (remove-hook 'kill-buffer-hook #'herdr-agent--buffer-died t))
                (when (buffer-live-p buffer) (kill-buffer buffer))
                (setf (herdr-agent-session-buffer session) nil))
            (error (push err errors))))
        (setf (herdr-agent-session-cleanup session)
              (append (and (or adapter-detached
                               (memq :adapter-detached
                                     (herdr-agent-session-cleanup session)))
                           '(:adapter-detached))
                      errors))
        (unless (or errors (herdr-agent-session-ownership session))
          (setf (herdr-agent-session-cleanup session) nil)
          (herdr-agent--unregister session)))))
  session)

(defun herdr-agent--native-args (kind action &optional reference)
  "Return arguments for native KIND ACTION and optional REFERENCE."
  (let* ((arguments (plist-get (herdr-agent--harness kind) :arguments))
         (entry (assq action arguments)))
    (unless entry
      (signal 'herdr-error
              (list (format "unsupported %s action for agent kind %s" action kind))))
    (mapcar (lambda (argument)
              (if (eq argument :reference) reference argument))
            (cdr entry))))

(cl-defun herdr-agent-start
    (kind name &key server-key project-root workspace args (attach t) timeout-ms (wait t))
  "Start native KIND named NAME on SERVER-KEY for PROJECT-ROOT in WORKSPACE.
ARGS follow KIND's own start arguments.  ATTACH controls terminal
attachment; TIMEOUT-MS limits startup; WAIT nil returns without waiting
for the agent to be ready."
  (herdr-agent-start-session
   kind name :server-key server-key :project-root project-root :workspace workspace
   :args (append (herdr-agent--native-args kind 'start) args)
   :attach attach :timeout-ms timeout-ms :wait wait))

(cl-defun herdr-agent-continue
    (kind name &key server-key project-root workspace (attach t) timeout-ms)
  "Continue the most recent native KIND session named NAME on SERVER-KEY.
PROJECT-ROOT and WORKSPACE select its location; ATTACH controls terminal
attachment; TIMEOUT-MS limits startup."
  (herdr-agent-start-session
   kind name :server-key server-key :project-root project-root :workspace workspace
   :args (herdr-agent--native-args kind 'continue) :attach attach :timeout-ms timeout-ms))

(cl-defun herdr-agent-resume
    (kind name reference &key server-key project-root workspace (attach t) timeout-ms)
  "Resume native KIND session REFERENCE named NAME on SERVER-KEY.
PROJECT-ROOT and WORKSPACE select its location; ATTACH controls terminal
attachment; TIMEOUT-MS limits startup."
  (unless (and (stringp reference) (> (length reference) 0))
    (user-error "A session reference is required"))
  (herdr-agent-start-session
   kind name :server-key server-key :project-root project-root :workspace workspace
   :args (herdr-agent--native-args kind 'resume reference)
   :attach attach :timeout-ms timeout-ms))

;;;; Past sessions

(defcustom herdr-agent-claude-projects-directory "~/.claude/projects/"
  "Where Claude Code keeps its sessions, one directory per working directory."
  :type 'directory
  :group 'herdr-agent)

(defcustom herdr-agent-codex-directory "~/.codex/"
  "Where Codex keeps its sessions and their index."
  :type 'directory
  :group 'herdr-agent)

(defcustom herdr-agent-session-limit 200
  "How many of a harness's most recent sessions are looked through."
  :type 'natnum
  :group 'herdr-agent)

(defun herdr-agent--file-part (file from to)
  "Return the bytes of FILE between FROM and TO, undecoded."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (ignore-errors (insert-file-contents-literally file nil from to))
    (buffer-string)))

(defun herdr-agent--json-field (key text &optional last)
  "Return the string KEY holds in the JSON TEXT, the LAST one when non-nil."
  (let ((regexp (concat "\"" (regexp-quote key)
                        "\":\"\\(\\(?:[^\"\\\\]\\|\\\\.\\)*\\)\""))
        found)
    (with-temp-buffer
      (insert text)
      (goto-char (if last (point-max) (point-min)))
      (when (if last
                (re-search-backward regexp nil t)
              (re-search-forward regexp nil t))
        (setq found (ignore-errors
                      (json-parse-string
                       (decode-coding-string
                        (concat "\"" (match-string 1) "\"") 'utf-8))))))
    found))

(defun herdr-agent--same-directory-p (one other)
  "Return non-nil when ONE and OTHER name the same directory."
  (equal (directory-file-name (expand-file-name one))
         (directory-file-name (expand-file-name other))))

(defun herdr-agent--newest-files (files)
  "Return FILES newest first, at most `herdr-agent-session-limit' of them."
  (seq-take (sort (mapcar (lambda (file)
                            (cons file (file-attribute-modification-time
                                        (file-attributes file))))
                          files)
                  (lambda (a b) (time-less-p (cdr b) (cdr a))))
            herdr-agent-session-limit))

(defcustom herdr-agent-prompt-title-width 60
  "How many characters of a session's first prompt stand in for its title."
  :type 'natnum
  :group 'herdr-agent)

(defun herdr-agent--claude-prompt (record)
  "Return the prompt the Claude Code RECORD carries, or nil.
A slash command reads as typed; other markup Claude Code wraps around a
turn carries no prompt."
  (when-let* (((equal (alist-get 'type record) "user"))
              ((not (alist-get 'isMeta record)))
              (content (alist-get 'content (alist-get 'message record)))
              (text (if (stringp content)
                        content
                      (seq-some (lambda (part)
                                  (and (equal (alist-get 'type part) "text")
                                       (alist-get 'text part)))
                                content)))
              (text (string-trim
                     (replace-regexp-in-string
                      "\\`\\[herdr message [^]]*\\]" "" text))))
    (cond
     ((string-match "<command-name>\\([^<]*\\)</command-name>" text)
      (let ((command (match-string 1 text)))
        (and (string-match "<command-args>\\([^<]+\\)</command-args>" text)
             (concat command " " (match-string 1 text)))))
     ((string-prefix-p "<" text) nil)
     ((not (string-empty-p text)) text))))

(defun herdr-agent--claude-first-prompt (head)
  "Return the first prompt in HEAD, the opening bytes of a session file."
  (when-let* ((prompt
               (seq-some (lambda (line)
                           (and (string-search "\"type\":\"user\"" line)
                                (herdr-agent--claude-prompt
                                 (ignore-errors
                                   (json-parse-string line :object-type 'alist
                                                      :null-object nil
                                                      :false-object nil)))))
                         (split-string (decode-coding-string head 'utf-8) "\n" t))))
    (truncate-string-to-width
     (replace-regexp-in-string
      (concat (regexp-quote (expand-file-name "~")) "/") "~/"
      (replace-regexp-in-string "[[:space:]]+" " " prompt) t t)
     herdr-agent-prompt-title-width nil nil "…")))

(defun herdr-agent-claude-sessions (directory)
  "Return the Claude Code sessions started in DIRECTORY, newest first.
A session is titled by the last title Claude Code gave it, which it
writes again as the conversation goes on, so the tail of its file holds
it.  A session Claude Code gave no title goes by its first prompt."
  (let ((folder (expand-file-name
                 (replace-regexp-in-string
                  "[^[:alnum:]]" "-"
                  (directory-file-name (expand-file-name directory)))
                 herdr-agent-claude-projects-directory)))
    (when (file-directory-p folder)
      (mapcar
       (lambda (cell)
         (let* ((file (car cell))
                (size (file-attribute-size (file-attributes file)))
                (tail (herdr-agent--file-part file (max 0 (- size 65536)) size))
                (head (herdr-agent--file-part file 0 65536)))
           (list (file-name-base file)
                 (or (herdr-agent--json-field "aiTitle" tail t)
                     (herdr-agent--json-field "aiTitle" head t)
                     (herdr-agent--claude-first-prompt head))
                 (cdr cell))))
       (herdr-agent--newest-files
        (directory-files folder t "\\`[^.].*\\.jsonl\\'"))))))

(defun herdr-agent--codex-titles ()
  "Return the name Codex last gave each session, keyed by its id."
  (let ((titles (make-hash-table :test #'equal))
        (index (expand-file-name "session_index.jsonl" herdr-agent-codex-directory)))
    (when (file-readable-p index)
      (with-temp-buffer
        (insert-file-contents index)
        (dolist (line (split-string (buffer-string) "\n" t))
          (when-let* ((record (ignore-errors
                                (json-parse-string line :object-type 'alist)))
                      (id (alist-get 'id record)))
            (puthash id (alist-get 'thread_name record) titles)))))
    titles))

(defun herdr-agent-codex-sessions (directory)
  "Return the Codex sessions started in DIRECTORY, newest first.
Each rollout opens with the directory its session ran in; the most
recent `herdr-agent-session-limit' rollouts are looked through."
  (let ((root (expand-file-name "sessions" herdr-agent-codex-directory)))
    (when (file-directory-p root)
      (let ((titles (herdr-agent--codex-titles)))
        (delq nil
              (mapcar
               (lambda (cell)
                 (let ((head (herdr-agent--file-part (car cell) 0 4096)))
                   (when-let* ((cwd (herdr-agent--json-field "cwd" head))
                               ((herdr-agent--same-directory-p cwd directory))
                               (id (herdr-agent--json-field "id" head)))
                     (list id (gethash id titles) (cdr cell)))))
               (herdr-agent--codex-rollouts root)))))))

(defun herdr-agent--codex-rollouts (root)
  "Return the newest rollouts under ROOT, at most `herdr-agent-session-limit'.
Rollouts sit in year, month and day folders and are named after the
time they began, so the newest are found by name without reading the
rest.  Each comes as a cons of the file and when it was last written."
  (let ((found nil)
        (folders (list root)))
    (dotimes (_ 3)
      (setq folders
            (mapcan (lambda (folder)
                      (seq-filter #'file-directory-p
                                  (nreverse (directory-files folder t "\\`[0-9]+\\'"))))
                    folders)))
    (catch 'enough
      (dolist (folder folders)
        (dolist (file (nreverse (directory-files folder t "\\`rollout-.*\\.jsonl\\'")))
          (push (cons file (file-attribute-modification-time (file-attributes file)))
                found)
          (when (>= (length found) herdr-agent-session-limit)
            (throw 'enough nil)))))
    (nreverse found)))

(defun herdr-agent-read-session (kind directory)
  "Read one of the KIND sessions started in DIRECTORY and return its reference.
Sessions are offered newest first by title and date; a harness that
lists none asks for the reference instead."
  (car (herdr-agent-read-session-among kind (list directory))))

(defun herdr-agent-read-session-among (kind directories)
  "Read one of the KIND sessions started in any of DIRECTORIES.
Return a cons of its reference and the directory it was started in.
Sessions are offered newest first by title and date, annotated with
their directory when there are several; a session an agent ran under a
name goes by that name, kept in `herdr-agent-names-file'.  A harness
that lists none asks for the reference instead, taken to belong to the
first directory."
  (let* ((function (plist-get (cdr (assoc kind herdr-agent-harnesses)) :sessions))
         (names (herdr-agent--stored-names))
         (sessions (and function
                        (sort (mapcan (lambda (directory)
                                        (mapcar (lambda (session)
                                                  (append (herdr-agent--kept-session-name
                                                           session names)
                                                          (list directory)))
                                                (funcall function directory)))
                                      directories)
                              (lambda (a b) (time-less-p (nth 2 b) (nth 2 a)))))))
    (if (null sessions)
        (cons (read-string (format "%s session reference: " kind))
              (car directories))
      (let* ((choices (mapcar (lambda (session)
                                (pcase-let ((`(,id ,title ,time ,directory) session))
                                  (list (format "%s  %s  %s"
                                                (format-time-string "%Y-%m-%d %H:%M" time)
                                                (or title "(untitled)")
                                                (substring id 0 (min 8 (length id))))
                                        id directory)))
                              sessions))
             (annotate (and (cdr directories)
                            (lambda (choice)
                              (when-let* ((directory (nth 2 (assoc choice choices))))
                                (concat "  " (propertize (abbreviate-file-name directory)
                                                         'face 'completions-annotations))))))
             (choice (completing-read
                      (format "Resume %s session: " kind)
                      (lambda (string predicate action)
                        (if (eq action 'metadata)
                            `(metadata (display-sort-function . identity)
                                       ,@(and annotate `((annotation-function . ,annotate))))
                          (complete-with-action action choices string predicate)))
                      nil t)))
        (pcase-let ((`(,_ ,id ,directory) (assoc choice choices)))
          (cons id directory))))))

(defun herdr-agent--in-project-p (agent project)
  "Return non-nil when AGENT belongs to PROJECT."
  (or (null project)
      (when-let* ((cwd (herdr-entry-directory agent)))
        (string-prefix-p (file-name-as-directory (herdr-agent--project project))
                         (file-name-as-directory (herdr-agent--project cwd))))))

(defun herdr-agent-resolve-target (target agents project mru)
  "Return TARGET from AGENTS, or PROJECT's project-local MRU target."
  (if target
      (or (cl-find target agents :key (lambda (agent) (alist-get 'terminal_id agent))
                   :test #'equal)
          (user-error "Unknown agent: %s" target))
    (or (cl-loop for terminal in mru
                 for agent = (cl-find terminal agents
                                      :key (lambda (item) (alist-get 'terminal_id item))
                                      :test #'equal)
                 when (and agent (herdr-agent--in-project-p agent project))
                 return agent)
        (user-error "No recent agent for this project"))))

(defun herdr-agent--current-target ()
  "Return the agent target attached to the current buffer."
  (gethash (current-buffer) herdr-agent--buffers))

(defun herdr-agent--visible-target ()
  "Return the first visible target for the current project."
  (cl-loop for key in (gethash (herdr-agent--project default-directory)
                               herdr-agent--projects)
           for session = (gethash key herdr-agent--sessions)
           for buffer = (and session (herdr-agent-session-buffer session))
           when (and (herdr-agent--live-session-p session)
                     (buffer-live-p buffer)
                     (equal key (gethash buffer herdr-agent--buffers))
                     (get-buffer-window buffer t))
           return key))

(defun herdr-agent--project-target ()
  "Return the most recent live target for the current project."
  (cl-find-if (lambda (key)
                (when-let* ((session (gethash key herdr-agent--sessions)))
                  (herdr-agent--live-session-p session)))
              (gethash (herdr-agent--project default-directory) herdr-agent--projects)))

(defun herdr-agent--public-target (target)
  "Return TARGET's server and terminal identity."
  (or (cond
       ((consp target)
        (cons (herdr-agent--canonical-server-key (car target)) (cdr target)))
       (target (cons (herdr-server-key) target))
       ((herdr-agent--current-target))
       ((herdr-agent--visible-target))
       ((herdr-agent--project-target)))
      (user-error "No recent agent for this project")))

(defun herdr-agent-resolve-session (&optional target)
  "Return the live session identified by TARGET."
  (pcase-let ((`(,server-key . ,terminal)
               (herdr-agent--public-target target)))
    (or (herdr-agent-find server-key terminal)
        (user-error "Unknown agent: %s" terminal))))

(defun herdr-agent-list (&optional server-key)
  "Return the agents reported by herdr on SERVER-KEY."
  (herdr-agent--with-server (or server-key (herdr-server-key))
    (append (alist-get 'agents (herdr-api-agent-list)) nil)))

(defun herdr-agent-list-async (callback &optional errback server-key)
  "Call CALLBACK with the agents herdr reports on SERVER-KEY, without waiting.
The agents are the ones `herdr-agent-list' returns.  ERRBACK is called
with the error instead when herdr cannot be reached or refuses."
  (herdr-agent--with-server (or server-key (herdr-server-key))
    (herdr-request-async
     "agent.list" nil
     (lambda (result) (funcall callback (append (alist-get 'agents result) nil)))
     errback)))

(defun herdr-agent-switch (target)
  "Focus TARGET in herdr and show its terminal buffer."
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (prog1
        (herdr-agent--with-server server-key
          (herdr-agent--call-with-request-target
           server-key terminal
           (lambda (request-target)
             (herdr-api-agent-focus request-target)
             (if-let* ((buffer (herdr-terminal-buffer terminal server-key)))
                 (herdr-display-buffer buffer)
               (when-let* ((agent (alist-get 'agent (herdr-api-agent-get request-target))))
                 (herdr-attach-entry (cons (cons 'server_key server-key) agent)))))))
      (herdr--record-session-target (cons server-key terminal)))))

(defconst herdr-agent-metadata-source "herdr-agent"
  "The source an agent's title is reported to herdr under.")

(defun herdr-agent-rename-async (target title callback &optional errback)
  "Rename TARGET to TITLE as `herdr-agent-rename' does, without waiting.
CALLBACK is called with herdr's answer to the rename.  ERRBACK is
called with the error instead when herdr cannot be reached or refuses."
  (condition-case target-name
      (cons (herdr-agent--rename-name-and-tokens title)
            (herdr-agent--public-target target))
    (user-error (when errback (funcall errback target-name)))
    (:success
     (pcase-let ((`((,name . ,tokens) ,server-key . ,terminal) target-name))
       (herdr-agent--with-server server-key
         (herdr-request-async
          "agent.rename"
          `((target . ,(herdr-agent--request-target server-key terminal))
            (name . ,name))
          (lambda (answer)
            (herdr-agent--report-title-async server-key terminal tokens)
            (funcall callback answer))
          errback))))))

(defun herdr-agent--report-title-async (server-key terminal tokens)
  "Report TOKENS as the title tokens of TERMINAL on SERVER-KEY, without waiting.
A report herdr does not take is dropped, as `herdr-agent-rename' drops
it."
  (let ((report
         (lambda (pane)
           (when pane
             (herdr-agent--with-server server-key
               (herdr-request-async
                "pane.report_metadata"
                `((pane_id . ,pane)
                  (source . ,herdr-agent-metadata-source)
                  (tokens . ,tokens))
                #'ignore #'ignore))))))
    (if-let* ((session (herdr-agent-find server-key terminal)))
        (funcall report (herdr-agent-session-pane session))
      (herdr-agent--with-server server-key
        (herdr-request-async
         "agent.get" `((target . ,(herdr-agent--request-target server-key terminal)))
         (lambda (result)
           (funcall report (alist-get 'pane_id (alist-get 'agent result))))
         #'ignore)))))

(defun herdr-agent-rename (target title)
  "Rename TARGET to TITLE, which herdr takes as its slug.
TITLE goes to the pane's `title' token as typed, for
`herdr-agent-entry-title' to show; a TITLE that is its own slug clears
the token.  A renamed branch stops being one to `herdr-agent-branch-of'.
Inside a `herdr-prefetch-rounds' run the rename goes out after the run
through `herdr-agent-rename-async', and nil is returned."
  (if herdr--request-recording
      (herdr--after-run (list 'herdr-agent-rename target title)
                        (lambda ()
                          (herdr-agent-rename-async target title #'ignore #'ignore)))
    (pcase-let* ((`(,name . ,tokens) (herdr-agent--rename-name-and-tokens title))
                 (`(,server-key . ,terminal) (herdr-agent--public-target target)))
      (prog1 (herdr-agent--with-server server-key
               (herdr-agent--call-with-request-target
                server-key terminal
                (lambda (request-target)
                  (herdr-api-agent-rename request-target :name name))))
        (ignore-error herdr-error
          (herdr-agent--with-pane
           target
           (lambda (pane)
             (herdr-api-pane-report-metadata
              pane herdr-agent-metadata-source :tokens tokens))))))))

(defun herdr-agent--rename-name-and-tokens (title)
  "Return (NAME . TOKENS) for renaming an agent to TITLE.
NAME is TITLE's slug.  TOKENS report the trimmed TITLE as the pane's
`title' token, or clear it when TITLE is its own slug, and clear
`branch_of'.  Signal `user-error' when TITLE has no slug."
  (let ((name (or (herdr-agent-name-slug title)
                  (user-error "No agent name in %S" title)))
        (title (string-trim title)))
    (cons name `((title . ,(if (equal name title) :null title))
                 (branch_of . :null)))))

(defun herdr-agent-branch-of (entry)
  "Return the title of the agent ENTRY was branched from, or nil.
A branch counts as one until it is renamed."
  (let ((parent (alist-get 'branch_of (alist-get 'tokens entry))))
    (and (stringp parent) (not (string-empty-p parent)) parent)))

(defun herdr-agent-branch-title (parent)
  "Return the title a branch of the agent titled PARENT starts under."
  (format "Branch: %s" parent))

(defun herdr-agent-mark-branch (session parent)
  "Show the started agent SESSION as a branch of the agent titled PARENT.
It goes by `herdr-agent-branch-title' and answers PARENT to
`herdr-agent-branch-of' until it is renamed."
  (herdr-agent--with-server (herdr-agent-session-server session)
    (herdr-api-pane-report-metadata
     (herdr-agent-session-pane session) herdr-agent-metadata-source
     :tokens `((title . ,(herdr-agent-branch-title parent))
               (branch_of . ,parent)))))

(defun herdr-agent-status (target)
  "Return the status of TARGET."
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (herdr-agent--with-server server-key
      (herdr-agent--call-with-request-target
       server-key terminal
       (lambda (request-target)
         (let ((status (alist-get 'agent (herdr-api-agent-get request-target))))
           (append status
                   (when-let* ((session (herdr-agent-find server-key terminal)))
                     (herdr-agent--run-adapter session :status)))))))))

(defun herdr-agent-stop (target)
  "Stop TARGET by closing its pane."
  (unless target
    (user-error "An agent target is required"))
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (herdr-agent--with-server server-key
      (herdr-agent--call-with-request-target
       server-key terminal
       (lambda (request-target)
         (when-let* ((agent (alist-get 'agent (herdr-api-agent-get request-target)))
                     (pane-id (alist-get 'pane_id agent)))
           (herdr-api-pane-close pane-id)))))))

(defun herdr-agent-stop-all ()
  "Stop all agents reported by herdr."
  (let ((server-key (herdr-server-key)))
    (herdr-agent--with-server server-key
      (dolist (agent (herdr-agent-list))
        (when-let* ((pane-id (alist-get 'pane_id agent)))
          (herdr-api-pane-close pane-id))))))

(defun herdr-agent-send-text (target text)
  "Send TEXT directly to TARGET's pane."
  (let ((session (herdr-agent-resolve-session target)))
    (herdr-agent--with-server (herdr-agent-session-server session)
      (herdr-api-pane-send-text (herdr-agent-session-pane session) text))))

(defun herdr-agent--with-pane (target function)
  "Call FUNCTION with the pane TARGET's agent runs in, on TARGET's server."
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (herdr-agent--with-server server-key
      (herdr-agent--call-with-request-target
       server-key terminal
       (lambda (request-target)
         (funcall function
                  (if-let* ((session (herdr-agent-find server-key terminal)))
                      (herdr-agent-session-pane session)
                    (alist-get 'pane_id
                               (alist-get 'agent
                                          (herdr-api-agent-get request-target))))))))))

(defun herdr-agent-paste (target text)
  "Paste TEXT into TARGET's pane through `pane.send_input'.
TEXT is passed unchanged, without an added submit key.  Bracketed-paste
protection depends on the receiving terminal's mode; without it, newlines
may submit input."
  (herdr-agent--with-pane
   target (lambda (pane) (herdr-api-pane-send-input pane :text text))))

(defun herdr-agent-run (target text)
  "Type TEXT into TARGET's pane and submit it, as `herdr-pane-run' does."
  (herdr-agent--with-pane target (lambda (pane) (herdr-pane-run pane text))))

(defun herdr-agent-read (target)
  "Return TARGET's current screen text with ANSI escapes stripped."
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (herdr-agent--with-server server-key
      (herdr-agent--call-with-request-target
       server-key terminal
       (lambda (request-target)
         (alist-get 'text
                    (alist-get 'read
                               (herdr-api-agent-read
                                "visible" request-target :strip-ansi t))))))))

(defcustom herdr-agent-preserve-draft t
  "Whether a draft in an agent's prompt survives a message sent to it.
A message goes out through the daemon, which appends it to whatever the
prompt already holds.  A terminal this Emacs holds and shows can be
driven directly instead: what is in the prompt is read, cleared, and put
back after the message, so a half-written line is not sent along with
it.  Every other session takes the message the way it always did."
  :type 'boolean
  :group 'herdr)

(defconst herdr-agent--prompt-blank "[ \t\u00a0]"
  "A blank cell of a terminal screen, which a prompt pads itself with.")

(defconst herdr-agent--prompt-filled "[^ \t\u00a0]"
  "A cell of a terminal screen carrying something.")

(defcustom herdr-agent-prompt-marker
  (concat "\\`" herdr-agent--prompt-blank "*\\(?:❯\\|›\\|▌\\|>\\)"
          herdr-agent--prompt-blank)
  "What the beginning of an agent's input line looks like on screen.
The draft is the text after the match, together with the lines below it
up to `herdr-agent-prompt-rule'."
  :type 'regexp
  :group 'herdr)

(defcustom herdr-agent-prompt-rule
  (concat "\\`" herdr-agent--prompt-blank "*[─━—_-]\\{8,\\}"
          herdr-agent--prompt-blank "*\\'")
  "What closes the box an agent's input line sits in."
  :type 'regexp
  :group 'herdr)

(defcustom herdr-agent-prompt-clear "\C-u"
  "What is sent to empty an agent's input line."
  :type 'string
  :group 'herdr)

(defcustom herdr-agent-prompt-submit "\r"
  "What is sent to submit an agent's input line."
  :type 'string
  :group 'herdr)

(defun herdr-agent--marker-width (line)
  "Return how far into LINE the text after the prompt marker begins."
  (and (string-match herdr-agent-prompt-marker line) (match-end 0)))

(defun herdr-agent--screen-trim (line)
  "Return LINE without the blank cells the screen padded it out with."
  (replace-regexp-in-string (concat herdr-agent--prompt-blank "+\\'") "" line))

(defun herdr-agent--screen-unindent (line width)
  "Return LINE without the blanks the prompt indents it by, at most WIDTH."
  (substring line (min width (or (string-match herdr-agent--prompt-filled line)
                                 (length line)))))

(defun herdr-agent-screen-draft (screen)
  "Return the draft standing in the input line of SCREEN, or nil.
Lines below the input line belong to the draft up to the rule closing
its box, and each of them is indented to the text after the marker: a
line that is not belongs to the transcript, whose sent messages carry
the marker too, and a screen caught before its box is drawn holds no
draft.  A line that wrapped and one the agent was made to break look
alike on a screen, and both are read as a break."
  (when screen
    (let* ((lines (split-string screen "\n"))
           (index (cl-position-if #'herdr-agent--marker-width lines :from-end t)))
      (when index
        (let* ((rest (nthcdr index lines))
               (width (herdr-agent--marker-width (car rest)))
               (body (cons (substring (car rest) width)
                           (seq-take-while
                            (lambda (line)
                              (not (string-match-p herdr-agent-prompt-rule line)))
                            (cdr rest))))
               (draft (and
                       (seq-every-p
                        (lambda (line)
                          (string-match-p
                           (format "\\`%s*\\'\\|\\`%s\\{%d\\}"
                                   herdr-agent--prompt-blank
                                   herdr-agent--prompt-blank width)
                           line))
                        (cdr body))
                       (herdr-agent--screen-trim
                        (mapconcat
                         (lambda (line)
                           (herdr-agent--screen-trim
                            (herdr-agent--screen-unindent line width)))
                         body "\n")))))
          (unless (member draft '(nil "")) draft))))))

(defun herdr-agent-draft (target)
  "Return the draft standing in TARGET's prompt, or nil.
Only a terminal this Emacs holds and shows can be read."
  (when-let* ((buffer (herdr-terminal-buffer (cdr target) (car target))))
    (herdr-agent-screen-draft (herdr-terminal-screen buffer))))

(defvar herdr-message--agent-shown nil
  "Non-nil when the buffer the message is written from shows its agent.")

(defun herdr-agent--prompt-locally (target text)
  "Send TEXT to TARGET's own terminal, under the draft its prompt holds.
Answers nil when the terminal is not this Emacs's to drive, or when its
prompt holds nothing to keep, leaving TEXT to go out through the daemon.
The terminal is shown first, since one off screen is not repainted and
reads as it was rather than as it is.  The clear, the message, its
submission and the draft are written in that order by one writer, so
none of them waits on the agent reacting."
  (when-let* ((buffer (herdr-terminal-buffer (cdr target) (car target))))
    (unless (or (get-buffer-window buffer t) herdr-message--agent-shown)
      (display-buffer buffer))
    (when-let* ((draft (herdr-agent-screen-draft (herdr-terminal-screen buffer)))
                ((herdr-terminal-send herdr-agent-prompt-clear buffer)))
      (herdr-terminal-paste text buffer)
      (herdr-terminal-send herdr-agent-prompt-submit buffer)
      (herdr-terminal-paste draft buffer)
      t)))

(defun herdr-agent-when-ready (session function)
  "Call FUNCTION with SESSION once herdr reports its agent ready.
SESSION is an agent session started without waiting."
  (letrec ((ready (lambda (started)
                    (when (eq started session)
                      (remove-hook 'herdr-agent-ready-functions ready)
                      (funcall function session)))))
    (add-hook 'herdr-agent-ready-functions ready)))

(defun herdr-agent-prompt-when-ready (session text)
  "Send TEXT to the agent SESSION starts once herdr reports it ready."
  (herdr-agent-when-ready
   session
   (lambda (session)
     (herdr-agent-prompt (cons (herdr-agent-session-server session)
                               (herdr-agent-session-terminal session))
                         text))))

(defun herdr-agent-prompt (target text)
  "Send TEXT to TARGET through herdr's agent API.
A draft standing in the prompt of a terminal this Emacs holds is kept
across the message when `herdr-agent-preserve-draft' allows it."
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (prog1
        (or (and herdr-agent-preserve-draft
                 (herdr-agent--prompt-locally (cons server-key terminal) text))
            (herdr-agent--with-server server-key
              (herdr-agent--call-with-request-target
               server-key terminal
               (lambda (request-target)
                 (herdr-api-agent-prompt request-target text)))))
      (herdr--record-session-target (cons server-key terminal)))))

(defvar herdr-send-context-functions nil
  "Functions returning context text for a selected agent entry.
Each function receives the entry and may return a string, or nil to let
another provider handle it.  `herdr-default-send-context' is the fallback.")

(defun herdr-agent--context-bounds ()
  "Return the region, or the current line, as the context at point."
  (if (use-region-p)
      (cons (region-beginning) (region-end))
    (cons (line-beginning-position) (line-end-position))))

(defun herdr-default-send-context (_entry)
  "Return the active region or current line as agent context.
A terminal is named without lines: what it shows is a screen that moves
on, not a text a line number keeps pointing into."
  (let ((bounds (herdr-agent--context-bounds)))
    (format "Emacs context\n%s: %s\nmode: %s\n\n%s"
            (if buffer-file-name "file" "buffer")
            (herdr-agent--place (car bounds) (cdr bounds))
            major-mode
            (herdr-agent--fenced (car bounds) (cdr bounds)))))

(defun herdr-agent--place (beginning end &optional directory)
  "Return the file or buffer BEGINNING to END is in, with the lines it covers.
A file under DIRECTORY is named relative to it, and any other in full; a
terminal's screen moves on, so it has no lines."
  (format "%s%s"
          (if (not buffer-file-name)
              (buffer-name)
            (let ((relative (and directory
                                 (file-relative-name buffer-file-name directory))))
              (if (and relative (not (string-prefix-p "../" relative))
                       (not (file-name-absolute-p relative)))
                  relative
                (expand-file-name buffer-file-name))))
          (if (herdr-terminal-screen-p)
              ""
            (let ((last (if (> end beginning) (1- end) beginning))
                  start-line end-line)
              (save-restriction
                (widen)
                (setq start-line (line-number-at-pos beginning)
                      end-line (line-number-at-pos last)))
              (if (= start-line end-line)
                  (format ":%d" start-line)
                (format ":%d-%d" start-line end-line))))))

(defun herdr-agent--fence (text)
  "Return TEXT in a fence it does not hold."
  (let ((text (string-trim-right text))
        (fence "```"))
    (while (string-search fence text)
      (setq fence (concat fence "`")))
    (concat fence "\n" text "\n" fence)))

(defun herdr-agent--fenced (beginning end)
  "Return the text from BEGINNING to END in a fence it does not hold."
  (herdr-agent--fence
   (substring-no-properties (filter-buffer-substring beginning end))))

(defun herdr-agent--send-context (entry)
  "Return context for agent ENTRY from the configured providers."
  (or (run-hook-with-args-until-success 'herdr-send-context-functions entry)
      (herdr-default-send-context entry)))

(defun herdr-agent--send-candidates ()
  "Return every running agent session eligible to receive context."
  (cl-remove-if-not
   (lambda (entry)
     (and (alist-get 'agent entry)
          (alist-get 'terminal_id entry)
          (herdr--entry-target entry)))
   (herdr-sessions)))

(defun herdr-agent--entry-project (entry)
  "Return the project root for agent ENTRY, or nil."
  (when-let* ((directory (herdr-entry-directory entry)))
    (condition-case nil
        (funcall herdr-project-root-function directory)
      (file-error nil))))

(defun herdr-agent-workspace-buffer-p (buffer)
  "Return non-nil when BUFFER sits in the current editor workspace.
A workspace package keeping a buffer list of its own is the one that
knows: `persp-mode', which doom's workspaces are built on, is asked
wherever it is loaded.  Without one every buffer is in the workspace
there is."
  (if (fboundp 'persp-contain-buffer-p)
      (persp-contain-buffer-p buffer)
    t))

(defcustom herdr-agent-workspace-buffer-predicate #'herdr-agent-workspace-buffer-p
  "Predicate saying whether a terminal buffer is in the current workspace.
It is called with the buffer.  This is what decides which attached
agents `herdr-toggle-agent' counts as being here, so an editor that
groups buffers its own way answers for itself."
  :type 'function
  :group 'herdr-agent)

(defun herdr-agent--send-scope-entries (entries scope)
  "Filter agent ENTRIES for send SCOPE."
  (pcase scope
    ('all entries)
    ('project
     (let* ((directory (or (and buffer-file-name
                                (file-name-directory buffer-file-name))
                           default-directory))
            (project (or (funcall herdr-project-root-function directory)
                         (user-error "Current buffer is not in a project"))))
       (cl-remove-if-not
        (lambda (entry)
          (when-let* ((entry-project (herdr-agent--entry-project entry)))
            (herdr--same-directory-p project entry-project)))
        entries)))
    ('workspace
     (let ((workspace (or (herdr-current-workspace-label)
                          (user-error "No current editor workspace"))))
       (cl-remove-if-not
        (lambda (entry)
          (or (when-let* ((directory (herdr-entry-directory entry)))
                (equal workspace (herdr-workspace-label directory)))
              (when-let* ((buffer (herdr--entry-buffer entry)))
                (funcall herdr-agent-workspace-buffer-predicate buffer))))
        entries)))
    (_ (error "Unknown send scope: %S" scope))))

(defun herdr-agent--last-send-entry (entries scope)
  "Return the most recently used member of ENTRIES for SCOPE."
  (or (cl-loop for target in herdr--recent-session-targets
               thereis (cl-find target entries :key #'herdr--entry-target
                                :test #'equal))
      (user-error "No recent herdr agent in the current %s"
                  (pcase scope
                    ('all "session set")
                    ('project "project")
                    ('workspace "workspace")))))

(defun herdr-agent--send-session (scope last)
  "Send context to an agent in SCOPE, selecting by LAST when non-nil."
  (let* ((all (herdr-agent--send-candidates))
         (_ (herdr--prune-session-targets all))
         (entries (herdr-agent--send-scope-entries all scope))
         (entry (if last
                    (herdr-agent--last-send-entry entries scope)
                  (herdr-read-agent "Send to agent session: " entries)))
         (target (herdr--entry-target entry)))
    (herdr-agent-prompt target (herdr-agent--send-context entry))))

;;;###autoload
(defun herdr-send-session ()
  "Send context at point to an agent selected from every session."
  (interactive)
  (herdr-agent--send-session 'all nil))

;;;###autoload
(defun herdr-send-recent-session ()
  "Send context at point to the last-used agent across all sessions."
  (interactive)
  (herdr-agent--send-session 'all t))

;;;###autoload
(defun herdr-send-project-session ()
  "Send context at point to a selected agent in the current project."
  (interactive)
  (herdr-agent--send-session 'project nil))

;;;###autoload
(defun herdr-send-recent-project-session ()
  "Send context at point to the last-used agent in the current project."
  (interactive)
  (herdr-agent--send-session 'project t))

;;;###autoload
(defun herdr-send-workspace-session ()
  "Send context at point to a selected agent in the current workspace."
  (interactive)
  (herdr-agent--send-session 'workspace nil))

;;;###autoload
(defun herdr-send-recent-workspace-session ()
  "Send context at point to the last-used agent in the current workspace."
  (interactive)
  (herdr-agent--send-session 'workspace t))

;;;; Kept names

(defcustom herdr-agent-names-file nil
  "File the names agents go by persist in.
Herdr forgets an agent's name and title when its server restarts or
hands off, while the harness session the agent runs keeps its id.  The
title each named agent shows is kept here under that id and given back
once the agent turns up nameless.  Nil keeps the file beside
`herdr-state-file'."
  :type '(choice (const :tag "Beside herdr-state-file" nil) file)
  :group 'herdr)

(defvar herdr-agent--stored-names nil
  "Cons of the names file last read and the titles it held.")

(defvar herdr-agent--restored-names nil
  "Server and terminal pairs whose kept name was given back this session.")

(defun herdr-agent--names-file ()
  "Return the file kept names live in, or nil when nothing is kept."
  (or herdr-agent-names-file
      (and herdr-state-file
           (expand-file-name "agent-names.eld"
                             (file-name-directory herdr-state-file)))))

(defun herdr-agent--stored-names ()
  "Return the kept titles, keyed by harness session."
  (let ((file (herdr-agent--names-file)))
    (unless (equal (car herdr-agent--stored-names) file)
      (setq herdr-agent--stored-names
            (cons file (and file (file-readable-p file)
                            (with-temp-buffer
                              (insert-file-contents file)
                              (ignore-error error
                                (let ((stored (read (current-buffer))))
                                  (and (listp stored) stored))))))))
    (cdr herdr-agent--stored-names)))

(defun herdr-agent--save-names (names)
  "Keep NAMES, the titles keyed by harness session, in the names file."
  (let ((file (herdr-agent--names-file)))
    (setq herdr-agent--stored-names (cons file names))
    (when file
      (make-directory (file-name-directory file) t)
      (with-temp-file file
        (let ((print-length nil) (print-level nil))
          (prin1 names (current-buffer))
          (insert "\n"))))))

(defun herdr-agent--session-id (entry)
  "Return the harness session agent ENTRY runs, or nil when it reports none."
  (let ((session (alist-get 'agent_session entry)))
    (when-let* (((listp session))
                (value (alist-get 'value session)))
      (cons (alist-get 'source session) value))))

(defun herdr-agent--kept-session-name (session names)
  "Return SESSION titled by the name NAMES keep for its reference, if any.
SESSION is a list of a reference, a title and a time; a kept terminal
title does not count as a name."
  (let ((name (seq-some (lambda (cell)
                          (and (equal (cdar cell) (car session))
                               (stringp (cdr cell))
                               (cdr cell)))
                        names)))
    (if name
        (cons (car session) (cons name (cddr session)))
      session)))

(defun herdr-agent--kept-title (entry)
  "Return the title named ENTRY shows, its `title' token or else its name."
  (let ((name (alist-get 'name entry))
        (title (alist-get 'title (alist-get 'tokens entry))))
    (if (and (stringp title) (equal (herdr-agent-name-slug title) name))
        title
      name)))

(defun herdr-agent--terminal-title (entry)
  "Return the terminal title nameless ENTRY shows, or nil."
  (let ((title (alist-get 'terminal_title_stripped entry)))
    (and (stringp title) (not (string-blank-p title)) title)))

(defun herdr-agent-keep-names (entries)
  "Keep the names ENTRIES go by, and give a kept one back to a nameless agent.
ENTRIES come from one server, and are answered with what is given back
already in them.  A name herdr.el holds as a placeholder is not kept,
and an agent whose name was given back is not asked again.  A nameless
agent's terminal title is kept as (terminal . TITLE) and given back to
its entry only, since the harness that set it may set another."
  (let* ((names (herdr-agent--stored-names))
         (kept names))
    (prog1
        (mapcar
         (lambda (entry)
           (let* ((id (herdr-agent--session-id entry))
                  (target (herdr--entry-target entry))
                  (session (and target (herdr-agent-find (car target) (cdr target))))
                  (stored (and id (cdr (assoc id kept)))))
             (cond
              ((null id) entry)
              ((alist-get 'name entry)
               (let ((title (herdr-agent--kept-title entry)))
                 (unless (or (and session (herdr-agent-session-placeholder session))
                             (member (cons (herdr-agent--canonical-server-key
                                            (herdr--entry-server entry))
                                           (alist-get 'name entry))
                                     herdr-agent--placeholders)
                             (equal title stored))
                   (setq kept (cons (cons id title)
                                    (cl-remove id kept :key #'car :test #'equal)))))
               entry)
              ((herdr-agent--terminal-title entry)
               (let ((title (cons 'terminal (herdr-agent--terminal-title entry))))
                 (unless (equal title stored)
                   (setq kept (cons (cons id title)
                                    (cl-remove id kept :key #'car :test #'equal)))))
               entry)
              ((eq (car-safe stored) 'terminal)
               (cons (cons 'terminal_title_stripped (cdr stored)) entry))
              ((and (stringp stored) target
                    (not (member target herdr-agent--restored-names)))
               (push target herdr-agent--restored-names)
               (if (ignore-error herdr-error
                     (herdr-agent-rename target stored)
                     t)
                   (let ((name (herdr-agent-name-slug stored)))
                     (append `((name . ,name)
                               (tokens . ((title . ,stored)
                                          ,@(alist-get 'tokens entry))))
                             (assq-delete-all 'tokens (copy-tree entry))))
                 entry))
              (t entry))))
         entries)
      (unless (eq kept names)
        (herdr-agent--save-names kept)))))

;;;; Messages

(defvar herdr-message-history nil
  "Messages sent to agents, most recent first.
Completion candidates and minibuffer history for `herdr-message-send-session'.")

(defvar-local herdr-message--target nil
  "Agent target the current message buffer sends to.")

(defvar-local herdr-message--context nil
  "Context text captured when the current message buffer was opened.")

(defvar-local herdr-message--window-configuration nil
  "Window configuration to restore when the message buffer closes.")

(defvar-keymap herdr-message-field-map
  :doc "Keys an integration adds to the field a message is written in.
The field's own keys stay in place, as does whatever keymap a caller
already put in `cera-session-keymap': this map is composed in front of
it rather than instead of it.  It is where a consumer puts what it can
do about the agent the message goes to, reached through
`herdr-message--pending'.  `C-<return>' sends without taking the cursor
to the agent, where cera's own `RET' sends as `herdr-message-show-agent'
says."
  "C-<return>" #'herdr-message-send-in-place)

(defvar herdr-message-minibuffer-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c '") #'herdr-message-edit-from-minibuffer)
    (define-key map (kbd "C-<return>") #'herdr-message-send-in-place)
    map)
  "Keys added to the minibuffer while reading an agent message.")

(defvar herdr-message-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'herdr-message-commit)
    (define-key map (kbd "C-<return>") #'herdr-message-send-in-place)
    (define-key map (kbd "C-c C-k") #'herdr-message-cancel)
    map)
  "Keymap for `herdr-message-mode'.")

(define-derived-mode herdr-message-mode text-mode "Herdr-Message"
  "Major mode for composing a message to a herdr agent.
\\<herdr-message-mode-map>\\[herdr-message-commit] sends the message with the
context captured when the buffer opened; \\[herdr-message-cancel] discards it.")

(defun herdr-message--context (entry)
  "Return message context for agent ENTRY from the current buffer.
Providers on `herdr-send-context-functions' answer first; without one,
the buffer contributes its current line, unless it shows the agent's own
conversation.  An active region is quoted with the message instead."
  (or (run-hook-with-args-until-success 'herdr-send-context-functions entry)
      (and (not (use-region-p))
           (not (when-let* ((target (herdr--entry-target entry)))
                  (herdr-message--conversation-p target)))
           (herdr-default-send-context entry))))

(defun herdr-message--compose (text context)
  "Return TEXT followed by a barrier and CONTEXT when CONTEXT is non-nil."
  (if context
      (concat text "\n\n---\n" (string-trim-right context))
    text))

(defvar herdr-message-compose-functions nil
  "Functions composing the prompt sent for a message.
Each receives the agent target, the trimmed message text, and the context
string or nil, and returns the prompt to send or nil to defer.  When none
returns a prompt, `herdr-message--compose' appends the context under a
barrier.")

(defvar herdr-message--selection nil
  "The region the message being written is about, quoted, or nil.")

(defvar herdr-message-conversation-functions nil
  "Functions saying whether the current buffer shows an agent's conversation.
Each is called with the agent target in the buffer a selection is taken
from, and returns non-nil when the buffer shows that agent's own
conversation, as a transcript view does.  The agent's terminal answers
without one.")

(defun herdr-message--conversation-p (target)
  "Return non-nil when the current buffer shows TARGET's conversation."
  (or (when-let* ((shown (herdr-agent-buffer-target (current-buffer))))
        (equal (herdr-agent--public-target shown)
               (herdr-agent--public-target target)))
      (run-hook-with-args-until-success 'herdr-message-conversation-functions
                                        target)))

(defun herdr-agent--blockquote (text)
  "Return TEXT as a Markdown blockquote.
The margin its lines share, as a terminal draws one, is left out."
  (let* ((lines (split-string (string-trim text "[\n]+" "[ \t\n]+")
                              "[ \t]*\n"))
         (margin (cl-loop for line in lines
                          unless (string-empty-p line)
                          minimize (string-match-p "[^ ]" line))))
    (mapconcat (lambda (line)
                 (if (string-empty-p line)
                     ">"
                   (concat "> " (substring line margin))))
               lines "\n")))

(defun herdr-message-quote (text &optional place conversation)
  "Return TEXT quoted as a message quotes the selection it is about, or nil.
TEXT taken from the agent's own conversation, as CONVERSATION says, is a
blockquote of what was said.  Any other is fenced under an @ mention of
PLACE, the file and lines it was taken from, or bare without one.  Blank
TEXT leaves the mention alone."
  (cond
   ((string-blank-p text) (and place (concat "@" place)))
   (conversation (herdr-agent--blockquote text))
   (t (concat (if place (concat "@" place "\n") "")
              (herdr-agent--fence text)))))

(defun herdr-message--quote-selection (&optional directory target)
  "Return the active region fenced under an @ mention of its file, or nil.
A file under DIRECTORY, where the agent works, is named relative to it.
Any other buffer goes unnamed: its name is how Emacs keeps it, not what
the message is about, and the context names it where there is one.  A
region of TARGET's own conversation is a blockquote of what was said."
  (when (use-region-p)
    (let ((beginning (region-beginning))
          (end (region-end)))
      (herdr-message-quote
       (substring-no-properties (filter-buffer-substring beginning end))
       (and buffer-file-name (herdr-agent--place beginning end directory))
       (and target (herdr-message--conversation-p target))))))

(defun herdr-message--with-selection (text)
  "Return TEXT under the selection the message is about, if any."
  (if herdr-message--selection
      (concat herdr-message--selection "\n\n" text)
    text))

(defvar herdr-message-preface-functions nil
  "Functions returning text sent just above a message.
Each is called with the agent target and returns a string or nil.  What
they return stands between a quoted selection and the message, and
neither the history nor `herdr-message-compose-functions' see it.  A
message with a preface may be empty.")

(defun herdr-message--preface (target)
  "Return what `herdr-message-preface-functions' give for TARGET, or nil."
  (let (prefaces)
    (run-hook-wrapped 'herdr-message-preface-functions
                      (lambda (function)
                        (when-let* ((preface (funcall function target))
                                    ((not (string-blank-p preface))))
                          (push (string-trim preface) prefaces))
                        nil))
    (and prefaces (string-join (nreverse prefaces) "\n\n"))))

(defun herdr-message--prefaced (preface text)
  "Return TEXT under PREFACE, either of which may be nil or empty."
  (string-join (seq-remove (lambda (part) (or (null part) (string-empty-p part)))
                           (list preface text))
               "\n\n"))

(defun herdr-message--send (target text context)
  "Send TEXT with CONTEXT to agent TARGET and record TEXT in history.
A region selected when the message was begun is quoted above TEXT, so
the prompt itself says what it is about.  Where no composer answers, a
context from `herdr-send-context-functions' is taken to quote it already."
  (let ((text (string-trim text))
        (preface (herdr-message--preface target)))
    (when (and (string-empty-p text) (not preface))
      (user-error "Message is empty"))
    (unless (string-empty-p text)
      (add-to-history 'herdr-message-history text))
    (herdr-agent-prompt target
                        (if-let* ((composed (run-hook-with-args-until-success
                                             'herdr-message-compose-functions
                                             target text context)))
                            (herdr-message--with-selection
                             (herdr-message--prefaced preface composed))
                          (let ((prefaced (herdr-message--prefaced preface text)))
                            (herdr-message--compose
                             (if context
                                 prefaced
                               (herdr-message--with-selection prefaced))
                             context))))
    target))

(defcustom herdr-message-show-agent t
  "What sending a message does with the agent's terminal.
`focus' shows it and takes the cursor to its prompt, t shows it and
keeps the window sent from selected, and nil leaves it alone.  A
terminal already on the selected frame is left in its window, and one
that nothing shows yet is attached.  `herdr-message-send-in-place' sends
without taking the cursor anywhere, whatever this says."
  :type '(choice (const :tag "Show it and go to its prompt" focus)
                 (const :tag "Show it" t)
                 (const :tag "Leave it alone" nil))
  :group 'herdr)

(defvar herdr-message--in-place nil
  "Non-nil when the message being sent leaves the cursor where it is.")

(defvar herdr-message-shown-functions nil
  "Functions telling whether the buffer written from stands for the agent.
Each is called in the buffer a message is written from, with the agent
target, and returns non-nil when that buffer already shows the agent - a
transcript of the session it runs, say.  The agent's terminal is then
left where it is, whatever `herdr-message-show-agent' says.")

(defun herdr-message--show-target (target)
  "Show TARGET's terminal after a message, as `herdr-message-show-agent' says."
  (cond
   ((or (null herdr-message-show-agent) herdr-message--agent-shown))
   ((and (eq herdr-message-show-agent 'focus) (not herdr-message--in-place))
    (if-let* ((buffer (herdr-terminal-buffer (cdr target) (car target))))
        (herdr-agent--focus-buffer buffer)
      (when-let* ((entry (herdr--entry-for-target target)))
        (herdr-agent--show-entry entry))))
   (t
    (let ((window (selected-window)))
      (if-let* ((buffer (herdr-terminal-buffer (cdr target) (car target))))
          (unless (get-buffer-window buffer)
            (display-buffer buffer))
        (when-let* ((entry (herdr--entry-for-target target)))
          (herdr-visit entry)))
      (when (and (window-live-p window) (not (eq window (selected-window))))
        (select-window window))))))

(defun herdr-message-send-in-place ()
  "Send the message being written, leaving the cursor where it is.
The terminal is still shown where `herdr-message-show-agent' shows one;
only the move to its prompt is left out.  The field, the minibuffer and
the message buffer each send this way on this key."
  (interactive)
  (if (derived-mode-p 'herdr-message-mode)
      (let ((herdr-message--in-place t))
        (herdr-message-commit))
    (setq herdr-message--in-place t)
    (if (minibufferp) (exit-minibuffer) (cera-accept))))

(defun herdr-message--target-label (target)
  "Return a short label for agent TARGET."
  (or (when-let* ((entry (cl-find target (herdr-sessions)
                                  :key #'herdr--entry-target :test #'equal)))
        (herdr--entry-label entry))
      (format "%s" (cdr target))))

(defun herdr-message--context-summary (context)
  "Return the file or buffer location line of CONTEXT text, or nil."
  (when context
    (seq-some (lambda (line)
                (and (string-match "\\`\\(?:file\\|buffer\\): \\(.+\\)" line)
                     (match-string 1 line)))
              (split-string context "\n"))))

(defun herdr-message--edit (target draft context)
  "Open a message buffer for TARGET holding DRAFT, sending with CONTEXT."
  (let ((agent-shown herdr-message--agent-shown)
        (selection herdr-message--selection)
        (configuration (current-window-configuration))
        (buffer (get-buffer-create "*herdr message*"))
        (summary (herdr-message--context-summary context)))
    (with-current-buffer buffer
      (herdr-message-mode)
      (setq herdr-message--target target
            herdr-message--context context
            herdr-message--window-configuration configuration
            header-line-format
            (format " Message to %s%s  —  C-c C-c send, C-c C-k cancel"
                    (herdr-message--target-label target)
                    (if summary (format "  [%s]" summary) "")))
      (setq-local herdr-message--agent-shown agent-shown)
      (setq-local herdr-message--selection selection)
      (erase-buffer)
      (when draft (insert draft)))
    (pop-to-buffer buffer)
    buffer))

(defun herdr-message--close ()
  "Kill the current message buffer and restore its window configuration."
  (let ((configuration herdr-message--window-configuration))
    (kill-buffer (current-buffer))
    (when configuration
      (set-window-configuration configuration))))

(defun herdr-message-commit ()
  "Send the current message buffer to its agent."
  (interactive)
  (unless (derived-mode-p 'herdr-message-mode)
    (user-error "Not in a herdr message buffer"))
  (let ((target (herdr-message--send
                 herdr-message--target
                 (buffer-substring-no-properties (point-min) (point-max))
                 herdr-message--context))
        (agent-shown herdr-message--agent-shown))
    (herdr-message--close)
    (let ((herdr-message--agent-shown agent-shown))
      (herdr-message--show-target target))))

(defun herdr-message-cancel ()
  "Discard the current message buffer."
  (interactive)
  (unless (derived-mode-p 'herdr-message-mode)
    (user-error "Not in a herdr message buffer"))
  (herdr-message--close))

(defvar herdr-message--pending nil
  "Target and context of the message being read, while it is being read.
A completion source in the field, or a command in the minibuffer, reads
the agent the message is going to from here.")

(defvar herdr-message--edited nil
  "Non-nil once the draft being read moved to a `herdr-message-mode' buffer.")

(defun herdr-message-edit-from-minibuffer ()
  "Leave the minibuffer and continue the message in a full buffer."
  (interactive)
  (let ((draft (minibuffer-contents))
        (pending herdr-message--pending))
    (throw 'exit
           (lambda ()
             (setq herdr-message--edited t)
             (herdr-message--edit (car pending) draft (cdr pending))))))

(defcustom herdr-message-read-function #'herdr-message-read-minibuffer
  "Function reading a message for an agent and sending it.
It is called with the agent target and the context at point, or nil.
`herdr-message-read-minibuffer' asks in the minibuffer.
`herdr-message-read-field' writes the message in a cera field under the
region or line it is about, and asks in the minibuffer where a process
streams into the buffer."
  :type '(choice (const :tag "Minibuffer" herdr-message-read-minibuffer)
                 (const :tag "Field under the source, with cera"
                        herdr-message-read-field)
                 function)
  :group 'herdr)

(defun herdr-message--target-harness (target)
  "Return the harness TARGET runs, from the attached session or the servers."
  (or (when-let* ((session (herdr-agent-find (car target) (cdr target))))
        (herdr-agent-session-kind session))
      (when-let* ((entry (herdr--entry-for-target target)))
        (alist-get 'agent entry))))

(defun herdr-message--field-prefix (target)
  "Return the mark drawn where the field closes into TARGET's message.
It is the vendor mark `herdr-status' draws beside the agent, so the field
carries the harness it is writing to in that harness's own colour.  The
dashboard is loaded for it, and a harness without a mark, or a missing
dashboard, draws the field bare."
  (when (or (fboundp 'herdr-status-harness-glyph)
            (require 'herdr-status nil t))
    (herdr-status-harness-glyph (herdr-message--target-harness target))))

(defun herdr-message-read-field (target context)
  "Read a message for TARGET in a field under the context at point.
The field sits under the region or line CONTEXT was taken from, which is
left unmarked — the region is its own highlight — and what is written
into the field is sent with CONTEXT.  Cancelling the field quits.
A buffer with a live process, where output streams into what the field
would sit in, asks in the minibuffer instead, as does a missing cera or
the minibuffer itself.  A terminal - a herdr attachment or any Ghostel
buffer - gets the field all the same, its screen held still while the
field is open where the backend can hold it."
  (if (and (not (minibufferp))
           (or (herdr-terminal-screen-p)
               (not (get-buffer-process (current-buffer))))
           (or (fboundp 'cera-read) (require 'cera nil t)))
      (let ((thaw (herdr-terminal-freeze))
            (cera-input-prefix (herdr-message--field-prefix target))
            (cera-session-keymap
             (if (bound-and-true-p cera-session-keymap)
                 (make-composed-keymap herdr-message-field-map cera-session-keymap)
               herdr-message-field-map))
            (herdr-message--pending (cons target context))
            (herdr-message--in-place nil))
        (herdr-message--show-target
         (herdr-message--send
          target
          (unwind-protect
              (cera-read herdr-message-history nil
                         (herdr-agent--context-bounds) nil)
            (when thaw (funcall thaw)))
          context)))
    (herdr-message-read-minibuffer target context)))

(defun herdr-field-open-p ()
  "Return non-nil while any cera field is being read over this buffer.
A message field is one of them, an annotation another; a buffer redrawn
under either would leave its brackets over rows they were not drawn for
and its markers pointing nowhere."
  (and (fboundp 'cera-field-open-p) (cera-field-open-p)))

(add-hook 'herdr-status-redraw-inhibit-functions #'herdr-field-open-p)

(defun herdr-message-read-minibuffer (target context)
  "Read a message for TARGET in the minibuffer and send it with CONTEXT.
Earlier messages are reached through the history keys.
\\<herdr-message-minibuffer-map>\\[herdr-message-edit-from-minibuffer] in the
minibuffer moves the draft to a `herdr-message-mode' buffer instead."
  (let ((herdr-message--pending (cons target context))
        (herdr-message--edited nil)
        (herdr-message--in-place nil)
        (history-add-new-input nil))
    (minibuffer-with-setup-hook
        (lambda ()
          (use-local-map (make-composed-keymap herdr-message-minibuffer-map
                                               (current-local-map))))
      (let ((text (read-string "Message: " nil 'herdr-message-history)))
        (unless herdr-message--edited
          (herdr-message--show-target
           (herdr-message--send target text context)))))))

(defun herdr-message--read (target context)
  "Read a message for TARGET and send it with CONTEXT.
`herdr-message-read-function' decides where the message is written."
  (let ((herdr-message--agent-shown
         (run-hook-with-args-until-success 'herdr-message-shown-functions target))
        (herdr-message--selection
         (and (use-region-p)
              (herdr-message--quote-selection
               (ignore-errors
                 (herdr-entry-directory (herdr--entry-for-target target)))
               target))))
    (funcall herdr-message-read-function target context)))

(defun herdr-message--session (scope last)
  "Message an agent in SCOPE, selecting by LAST when non-nil."
  (let* ((all (herdr-agent--send-candidates))
         (_ (herdr--prune-session-targets all))
         (entries (herdr-agent--send-scope-entries all scope))
         (entry (if last
                    (herdr-agent--last-send-entry entries scope)
                  (save-mark-and-excursion
                    (herdr-read-agent
                     "Message agent: " entries
                     (and (eq scope 'all)
                          (ignore-errors
                            (herdr-agent--send-scope-entries entries 'workspace)))))))
         (target (herdr--entry-target entry)))
    (herdr-message--read target (herdr-message--context entry))))

;;;###autoload
(defun herdr-message-send-session ()
  "Message an agent selected from every session, with context at point."
  (interactive)
  (herdr-message--session 'all nil))

;;;###autoload
(defun herdr-message-send-recent-session ()
  "Message the last-used agent across all sessions, with context at point."
  (interactive)
  (herdr-message--session 'all t))

;;;###autoload
(defun herdr-message-send-project-session ()
  "Message a selected agent in the current project, with context at point."
  (interactive)
  (herdr-message--session 'project nil))

;;;###autoload
(defun herdr-message-send-recent-project-session ()
  "Message the last-used agent in the current project, with context at point."
  (interactive)
  (herdr-message--session 'project t))

;;;###autoload
(defun herdr-message-send-workspace-session ()
  "Message a selected agent in the current workspace, with context at point."
  (interactive)
  (herdr-message--session 'workspace nil))

;;;###autoload
(defun herdr-message-send-recent-workspace-session ()
  "Message the last-used agent in the current workspace, with context at point."
  (interactive)
  (herdr-message--session 'workspace t))

;;;; Primary agents

(defvar-local herdr-current-agent nil
  "Composite target of the agent associated with the current buffer.")

(defvar herdr--project-agents nil
  "Alist of project roots to the composite agent target bound to each.")

(defvar herdr--workspace-agents nil
  "Alist of workspace labels to the composite agent target bound to each.")

(defun herdr--current-project-root ()
  "Return the current buffer's project root, or nil."
  (let ((directory (or (and buffer-file-name
                            (file-name-directory buffer-file-name))
                       default-directory)))
    (condition-case nil
        (funcall herdr-project-root-function directory)
      (file-error nil))))

(defun herdr-primary-agent-target ()
  "Return the primary agent target for the current buffer, or nil.
The buffer binding wins over the project binding, which wins over the
workspace binding.  Bindings whose agent is gone are dropped."
  (let ((live (delq nil (mapcar #'herdr--entry-target
                                (herdr-agent--send-candidates))))
        (project (herdr--current-project-root))
        (workspace (herdr-current-workspace-label)))
    (unless (member herdr-current-agent live)
      (setq herdr-current-agent nil))
    (setq herdr--project-agents
          (cl-remove-if-not (lambda (binding) (member (cdr binding) live))
                            herdr--project-agents)
          herdr--workspace-agents
          (cl-remove-if-not (lambda (binding) (member (cdr binding) live))
                            herdr--workspace-agents))
    (or herdr-current-agent
        (and project (cdr (assoc project herdr--project-agents)))
        (and workspace (cdr (assoc workspace herdr--workspace-agents))))))

(defun herdr--read-agent-target (prompt)
  "Read a running agent with PROMPT and return its composite target."
  (let ((all (herdr-agent--send-candidates)))
    (herdr--prune-session-targets all)
    (herdr--entry-target (herdr-read-agent prompt all))))

;;;###autoload
(defun herdr-associate-agent (target)
  "Bind agent TARGET as the current buffer's primary agent."
  (interactive (list (herdr--read-agent-target "Primary agent for this buffer: ")))
  (setq herdr-current-agent target)
  (message "Buffer %s now messages %s"
           (buffer-name) (herdr-message--target-label target))
  target)

;;;###autoload
(defun herdr-associate-project-agent (target)
  "Bind agent TARGET as the current project's primary agent."
  (interactive (list (herdr--read-agent-target "Primary agent for this project: ")))
  (let ((project (or (herdr--current-project-root)
                     (user-error "Current buffer is not in a project"))))
    (setf (alist-get project herdr--project-agents nil nil #'equal) target)
    (message "Project %s now messages %s"
             (abbreviate-file-name project)
             (herdr-message--target-label target))
    target))

;;;###autoload
(defun herdr-associate-workspace-agent (target)
  "Bind agent TARGET as the current workspace's primary agent."
  (interactive (list (herdr--read-agent-target "Primary agent for this workspace: ")))
  (let ((workspace (or (herdr-current-workspace-label)
                       (user-error "No current editor workspace"))))
    (setf (alist-get workspace herdr--workspace-agents nil nil #'equal) target)
    (message "Workspace %s now messages %s"
             workspace (herdr-message--target-label target))
    target))

;;;###autoload
(defun herdr-dissociate-agent (&optional all)
  "Clear the current buffer's primary agent.
With prefix argument ALL, also clear the current project's and
workspace's bindings."
  (interactive "P")
  (setq herdr-current-agent nil)
  (when all
    (when-let* ((project (herdr--current-project-root)))
      (setf (alist-get project herdr--project-agents nil t #'equal) nil))
    (when-let* ((workspace (herdr-current-workspace-label)))
      (setf (alist-get workspace herdr--workspace-agents nil t #'equal) nil)))
  (message "Primary agent cleared"))

(defun herdr--primary-or-bind-target ()
  "Return the primary agent target, binding the project on first use."
  (or (herdr-primary-agent-target)
      (let ((target (herdr--read-agent-target "Primary agent: "))
            (project (herdr--current-project-root)))
        (if project
            (setf (alist-get project herdr--project-agents nil nil #'equal)
                  target)
          (setq herdr-current-agent target))
        target)))

(defun herdr--entry-for-target (target)
  "Return the running session entry for TARGET, or nil."
  (cl-find target (herdr-agent--send-candidates)
           :key #'herdr--entry-target :test #'equal))

;;;###autoload
(defun herdr-message-send-primary-session ()
  "Message the primary agent for the current buffer, with context at point.
Without a binding, read an agent and bind it to the current project."
  (interactive)
  (let ((target (herdr--primary-or-bind-target)))
    (herdr-message--read target
                         (herdr-message--context
                          (herdr--entry-for-target target)))))

;;;###autoload
(defun herdr-send-primary-session ()
  "Send context at point to the primary agent for the current buffer."
  (interactive)
  (let ((target (herdr--primary-or-bind-target)))
    (herdr-agent-prompt target
                        (herdr-agent--send-context
                         (herdr--entry-for-target target)))))

(defun herdr-agent-escape (target)
  "Send escape to TARGET through herdr's agent API."
  (herdr-agent-send-keys target '("esc")))

(defun herdr-agent-newline (target)
  "Send return to TARGET through herdr's agent API."
  (herdr-agent-send-keys target '("enter")))

(defun herdr-agent-send-keys (target keys)
  "Send KEYS, a list of key names, to TARGET through herdr's agent API.
Unlike `herdr-agent-prompt' this drives the pane directly, so it reaches
an agent that is blocked waiting on interactive input."
  (pcase-let ((`(,server-key . ,terminal) (herdr-agent--public-target target)))
    (herdr-agent--with-server server-key
      (herdr-agent--call-with-request-target
       server-key terminal
       (lambda (request-target)
         (herdr-api-agent-send-keys (vconcat keys) request-target))))))

(defcustom herdr-agent-key-delay 0.05
  "Seconds `herdr-agent-type-keys' waits after each key.
A burst sent at once drops keys, so each goes on its own."
  :type 'number
  :group 'herdr-agent)

(defun herdr-agent-type-keys (target keys)
  "Send KEYS, a list of key names, to TARGET one at a time."
  (dolist (key keys)
    (herdr-agent-send-keys target (list key))
    (sleep-for herdr-agent-key-delay)))

;;;; Foreground agent

(defun herdr-agent--foreground-entry (entries &optional any)
  "Return the foreground agent among ENTRIES, or nil.
The one used most recently from Emacs wins, then the one herdr itself
has focused.  ANY settles for the first of ENTRIES rather than nothing,
which is what a workspace that holds agents at all wants: one of them is
the agent there, and asking which would be asking about a room you are
already standing in."
  (or (cl-loop for target in herdr--recent-session-targets
               thereis (cl-find target entries :key #'herdr--entry-target
                                :test #'equal))
      (seq-find (lambda (entry) (eq (alist-get 'focused entry) t)) entries)
      (and any (car entries))))

(defun herdr-agent--foreground-or-read-entry (choose)
  "Return the foreground agent entry for the current workspace.
An agent in the workspace always answers; failing that the agent last
used anywhere does.  Only a CHOOSE, the prefix argument, or a workspace
with no agent and nothing used yet, asks."
  (let* ((all (herdr-agent--send-candidates))
         (_ (herdr--prune-session-targets all))
         (entries (if (herdr-current-workspace-label)
                      (herdr-agent--send-scope-entries all 'workspace)
                    all)))
    (or (and (not choose)
             (or (herdr-agent--foreground-entry entries t)
                 (herdr-agent--foreground-entry all)))
        (herdr-read-agent "Agent: " all))))

(defun herdr-agent--cycle (step)
  "Make the agent STEP places on from the foreground one the foreground one.
The agents are the workspace's, or every agent where the workspace holds
none, in the order herdr lists them: the ones `herdr-message-send' takes
its agent from, so the one cycled to is the one written to next."
  (let* ((all (herdr-agent--send-candidates))
         (_ (herdr--prune-session-targets all))
         (pool (or (and (herdr-current-workspace-label)
                        (herdr-agent--send-scope-entries all 'workspace))
                   all)))
    (unless pool
      (user-error "No herdr agent is running"))
    (let* ((current (herdr-agent--foreground-entry pool))
           (index (if current
                      (cl-position current pool)
                    (if (> step 0) -1 0)))
           (position (mod (+ index step) (length pool)))
           (entry (nth position pool)))
      (herdr--record-session-target (herdr--entry-target entry))
      (message "Agent: %s (%d/%d)"
               (herdr--entry-label entry) (1+ position) (length pool))
      entry)))

;;;###autoload
(defun herdr-next-agent (&optional n)
  "Make the Nth next agent of this workspace the one messages go to."
  (interactive "p")
  (herdr-agent--cycle (or n 1)))

;;;###autoload
(defun herdr-previous-agent (&optional n)
  "Make the Nth previous agent of this workspace the one messages go to."
  (interactive "p")
  (herdr-agent--cycle (- (or n 1))))

(defun herdr-agent--shown-window ()
  "Return the window on the selected frame whose agent is to be hidden.
The selected window when it shows an agent, then the shown agent used
most recently, then any shown agent."
  (let ((windows (seq-filter
                  (lambda (window)
                    (herdr-agent-buffer-target (window-buffer window)))
                  (window-list))))
    (or (car (memq (selected-window) windows))
        (cl-loop for target in herdr--recent-session-targets
                 thereis (seq-find
                          (lambda (window)
                            (equal (herdr-agent-buffer-target
                                    (window-buffer window))
                                   target))
                          windows))
        (car windows))))

(defun herdr-agent--hide-window (window)
  "Take WINDOW off the screen, keeping its buffer."
  (if (eq (window-deletable-p window) t)
      (delete-window window)
    (switch-to-prev-buffer window 'bury)))

(defcustom herdr-toggle-agent-display-action nil
  "Display action `herdr-toggle-agent' shows an agent's terminal under.
Nil leaves the placement to `display-buffer-alist', so whatever popup
rule the editor already holds for herdr terminals decides where the
agent lands and whether it takes focus."
  :type '(choice (const :tag "Whatever the editor's rules say" nil) sexp)
  :group 'herdr-agent)

(defconst herdr-agent--nowhere '(display-buffer-no-window (allow-no-window . t))
  "Display action putting a buffer nowhere.
An attach shows what it attached on its own; suppressing that leaves the
buffer to go out once, through the rules the editor keeps for it.")

(defun herdr-agent--workspace-entries (entries)
  "Return the members of ENTRIES this workspace can be said to hold.
The editor's workspace label picks them wherever an agent answers to
it.  A workspace named for no project of its own, or holding several,
falls back to the project at point and then to every agent running, so
what is offered is the nearest thing rather than nothing."
  (or (and (herdr-current-workspace-label)
           (ignore-errors (herdr-agent--send-scope-entries entries 'workspace)))
      (ignore-errors (herdr-agent--send-scope-entries entries 'project))
      entries))

(defun herdr-agent--attached-entries (entries)
  "Return the members of ENTRIES this workspace already holds a buffer for.
Membership is the editor's own, through
`herdr-agent-workspace-buffer-predicate': an agent attached into this
workspace is here whatever directory it works in.  The one reached for
most recently leads, so a workspace with several answers with the one
last worked in."
  (herdr-recent-first
   (seq-filter (lambda (entry)
                 (when-let* ((buffer (herdr--entry-buffer entry)))
                   (funcall herdr-agent-workspace-buffer-predicate buffer)))
               entries)))

(defun herdr-agent--focus-buffer (buffer)
  "Show BUFFER, take the cursor to its prompt, and return its window.
The editor's own rules place the window; taking the cursor there is not
theirs to decide, since the point of showing an agent is to type at it."
  (when-let* ((window (display-buffer buffer herdr-toggle-agent-display-action)))
    (select-window window)
    (herdr-terminal-goto-prompt buffer)
    window))

(defun herdr-agent--show-entry (entry)
  "Show ENTRY's terminal and return the window it went to.
The buffer goes out through `display-buffer', so the editor's own rules
place it, and an entry nothing shows yet is attached without being put
anywhere first rather than taking a window of herdr's choosing."
  (when-let* ((buffer (or (herdr--entry-buffer entry)
                          (let ((herdr-display-buffer-action herdr-agent--nowhere))
                            (herdr-attach-entry entry))))
              ((buffer-live-p buffer)))
    (herdr--record-session-target (herdr--entry-target entry))
    (herdr-agent--focus-buffer buffer)))

(defun herdr-agent--start-in-workspace ()
  "Start an agent where the current workspace works, after asking which.
The workspace is left as it is: the agent opens in it rather than the
editor moving to the agent."
  (let* ((kind (completing-read "No agent here.  Start harness: "
                                (mapcar #'car herdr-agent-harnesses) nil t))
         (session (let ((herdr-display-buffer-action herdr-agent--nowhere))
                    (herdr-agent-start
                     kind nil
                     :project-root (or (funcall herdr-project-root-function)
                                       default-directory)
                     :workspace (herdr-current-workspace-label))))
         (buffer (and session (herdr-agent-session-buffer session))))
    (when (buffer-live-p buffer)
      (herdr-agent--focus-buffer buffer))))

;;;###autoload
(defun herdr-toggle-agent (&optional choose)
  "Show this workspace's agent, or take the one on screen off it.
A herdr terminal already on the frame is hidden: its window goes, its
buffer stays, and nothing else moves.  Otherwise the workspace answers
with the agent it has attached and worked in most recently, shown
wherever the editor's own rules put a herdr terminal.  A workspace
holding no attached agent reads one of the agents running in it, and a
workspace running none offers to start one.  CHOOSE, the prefix
argument, reads an agent whatever is on screen.

The current workspace stays the current one throughout: nothing here
switches to where an agent happens to live, and hiding one keeps its
buffer and everything else about its window."
  (interactive "P")
  (if-let* ((window (and (not choose) (herdr-agent--shown-window))))
      (herdr-agent--hide-window window)
    (let* ((all (herdr-agent--send-candidates))
           (_ (herdr--prune-session-targets all))
           (attached (unless choose (herdr-agent--attached-entries all)))
           (entries (herdr-agent--workspace-entries all)))
      (cond
       (attached (herdr-agent--show-entry (car attached)))
       (entries (herdr-agent--show-entry
                 (herdr-read-agent "Show agent: " entries)))
       (t (herdr-agent--start-in-workspace))))))

;;;###autoload
(defun herdr-switch-agent (&optional all)
  "Read one of this workspace's agents and show it at its prompt.
The workspace's agents are the ones `herdr-toggle-agent' would reach
for; ALL, the prefix argument, offers every agent running instead.  An
agent nothing shows yet is attached, and either way the cursor ends up
where the agent takes input."
  (interactive "P")
  (let* ((entries (herdr-agent--send-candidates))
         (_ (herdr--prune-session-targets entries))
         (pool (if all entries (herdr-agent--workspace-entries entries))))
    (unless pool
      (user-error "No herdr agent is running"))
    (herdr-agent--show-entry
     (herdr-read-agent (if all "Switch to agent: " "Switch to agent here: ")
                       pool))))

;;;###autoload
(defun herdr-message-send (&optional choose)
  "Write a message to the agent at hand, carrying the context at point.
The agent is the foreground one of the workspace, resolved the way
`herdr-toggle-agent' resolves it, which is what makes this the command
to reach for; CHOOSE, the prefix argument, reads one instead.  The
`herdr-message-send-...' commands name a scope to pick from rather than
taking the agent already in front of you."
  (interactive "P")
  (let ((entry (herdr-agent--foreground-or-read-entry choose)))
    (herdr-message--read (herdr--entry-target entry)
                         (herdr-message--context entry))))

;;;###autoload
(defun herdr-send (&optional choose)
  "Send the context at point to the agent at hand, writing nothing.
The agent is resolved as `herdr-message-send' resolves it, and CHOOSE,
the prefix argument, reads one instead.  Where that command opens a
field to write in, this one sends the region or the current line as it
stands."
  (interactive "P")
  (let ((entry (herdr-agent--foreground-or-read-entry choose)))
    (herdr-agent-prompt (herdr--entry-target entry)
                        (herdr-agent--send-context entry))))

;;;; An agent's own terminal

;;;###autoload
(defun herdr-message-send-here ()
  "Write a message to the agent whose terminal this is, with context at point.
Where `herdr-message-send' takes the agent at hand, this takes the one
the buffer shows: the session under point is the one written to."
  (interactive)
  (let ((target (herdr-agent-buffer-target (current-buffer))))
    (unless target
      (user-error "No herdr agent is attached to %s" (buffer-name)))
    (herdr-message--read target
                         (herdr-message--context (herdr--entry-for-target target)))))

(defun herdr-agent-escape-here ()
  "Send escape to the terminal, and hand it the keyboard when repeated.
A second escape in a row opens the rewind picker of Claude Code and
Codex, whose arrows and return then go to the terminal in insert state."
  (interactive)
  (herdr-terminal-send "\e")
  (when (and (eq last-command this-command) (fboundp 'evil-insert-state))
    (evil-insert-state)))

(defun herdr-agent-rewind-here ()
  "Open the agent's rewind picker and hand the terminal the keyboard."
  (interactive)
  (herdr-terminal-send "\e")
  (sleep-for herdr-agent-key-delay)
  (herdr-terminal-send "\e")
  (when (fboundp 'evil-insert-state)
    (evil-insert-state)))

(defun herdr-agent-let-go (target)
  "Let go of agent TARGET, returning non-nil when Emacs held it.
Its Emacs session detaches and the buffer showing its terminal goes;
the pane runs on."
  (let ((session (ignore-error user-error (herdr-agent-resolve-session target)))
        (buffer (herdr-terminal-buffer (cdr target) (car target))))
    (when session (herdr-agent-detach session))
    (when (buffer-live-p buffer) (kill-buffer buffer))
    (or session buffer)))

(defun herdr-agent--here ()
  "Return the target of the agent whose terminal this is."
  (or (herdr-agent-buffer-target (current-buffer))
      (user-error "No herdr agent is attached to %s" (buffer-name))))

(defun herdr-agent-detach-here ()
  "Let go of the agent whose terminal this is, leaving its pane running."
  (interactive)
  (let* ((target (herdr-agent--here))
         (label (herdr-message--target-label target)))
    (herdr-agent-let-go target)
    (message "Detached %s, its pane left running" label)))

(defun herdr-agent-close-here ()
  "Close the pane of the agent whose terminal this is, after confirmation."
  (interactive)
  (let* ((target (herdr-agent--here))
         (label (herdr-message--target-label target)))
    (when (yes-or-no-p (format "Close %s? " label))
      (herdr-agent-let-go target)
      (herdr-agent-stop target))))

(defcustom herdr-agent-history-files
  '(("claude" . "~/.claude/history.jsonl")
    ("codex" . "~/.codex/history.jsonl"))
  "Where each harness keeps the prompts it was sent, by harness kind."
  :type '(alist :key-type string :value-type file)
  :group 'herdr-agent)

(defcustom herdr-agent-history-ignore "\\`\\[herdr message "
  "What a prompt in a harness's history that was not typed starts with.
A message herdr delivered to the agent opens with such a header."
  :type 'regexp
  :group 'herdr-agent)

(defun herdr-agent--history-text (record)
  "Return the prompt of the history RECORD, its pasted texts filled in."
  (let ((text (or (gethash "display" record) (gethash "text" record) ""))
        (pasted (gethash "pastedContents" record)))
    (when (hash-table-p pasted)
      (maphash (lambda (id paste)
                 (when-let* ((content (and (hash-table-p paste)
                                           (gethash "content" paste))))
                   (setq text (replace-regexp-in-string
                               (format "\\[Pasted text #%s[^]]*\\]" id)
                               content text t t))))
               pasted))
    text))

(defun herdr-agent-prompt-history (kind directories)
  "Return the prompts the harness KIND was sent, newest first, without repeats.
A history that records each prompt's project keeps those of DIRECTORIES."
  (when-let* ((file (alist-get kind herdr-agent-history-files nil nil #'equal))
              (file (expand-file-name file))
              ((file-readable-p file)))
    (let ((projects (mapcar (lambda (directory)
                              (concat "\"project\":"
                                      (json-serialize (directory-file-name
                                                       (expand-file-name directory)))))
                            (delq nil directories)))
          prompts)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-max))
        (while (= 0 (forward-line -1))
          (let ((line (buffer-substring-no-properties (point) (line-end-position))))
            (when (or (not (string-search "\"project\":" line))
                      (seq-some (lambda (project) (string-search project line))
                                projects))
              (when-let* ((record (ignore-errors (json-parse-string line)))
                          (text (herdr-agent--history-text record))
                          ((not (string-blank-p text)))
                          ((not (string-match-p herdr-agent-history-ignore text))))
                (push text prompts))))))
      (delete-dups (nreverse prompts)))))

(defun herdr-agent-history-here ()
  "Put a prompt this agent's harness was sent before into its input.
The prompts are those of this project in the harness's own history,
and a draft standing in the input starts the search; the one chosen
replaces the input and the terminal takes the keyboard."
  (interactive)
  (let* ((target (herdr-agent--here))
         (draft (herdr-agent-draft target))
         (entry (herdr--entry-for-target target))
         (prompts (or (herdr-agent-prompt-history
                       (alist-get 'agent entry)
                       (list (alist-get 'cwd entry) (herdr-entry-directory entry)))
                      herdr-message-history
                      (user-error "No prompts sent to %s"
                                  (herdr-message--target-label target))))
         (prompt (completing-read
                  "Prompt: "
                  (lambda (string predicate action)
                    (if (eq action 'metadata)
                        '(metadata (display-sort-function . identity))
                      (complete-with-action action prompts string predicate)))
                  nil t draft)))
    (herdr-terminal-send herdr-agent-prompt-clear)
    (herdr-terminal-paste prompt)
    (when (fboundp 'evil-insert-state)
      (evil-insert-state))))

(defcustom herdr-agent-output-regexp "^ +[⎿└] +"
  "Regexp of the line where a tool's output opens in an agent's terminal.
Claude Code draws it under `⎿' and Codex under `└'."
  :type 'regexp
  :group 'herdr)

(defun herdr-agent-block-bounds (&optional inner output)
  "Return (BEG . END) of the block of the agent's scrollback at point.
A block is a line an agent starts at the left margin - a prompt, an
answer, a tool call - and the indented lines under it, which is how
Claude Code and Codex both draw a conversation.  INNER leaves out the
mark it opens with and the blanks after it.  OUTPUT narrows to the
tool's output in the block, from the line `herdr-agent-output-regexp'
matches, and answers nil in a block with none."
  (save-excursion
    (let* ((start (progn (forward-line 0)
                         (while (and (not (bobp)) (not (looking-at-p "[^ \t\n]")))
                           (forward-line -1))
                         (and (looking-at-p "[^ \t\n]") (point))))
           (end (and start
                     (progn (forward-line 1)
                            (while (and (not (eobp)) (not (looking-at-p "[^ \t\n]")))
                              (forward-line 1))
                            (point))))
           (beg (if (not output)
                    start
                  (goto-char start)
                  (and start (re-search-forward herdr-agent-output-regexp end t)
                       (line-beginning-position)))))
      (when beg
        (if (not inner)
            (cons beg end)
          (goto-char beg)
          (if output
              (re-search-forward herdr-agent-output-regexp end)
            (forward-char 1)
            (skip-chars-forward " "))
          (let ((inner-beg (point)))
            (goto-char end)
            (skip-chars-backward " \t\n" inner-beg)
            (cons inner-beg (point))))))))

(defvar-keymap herdr-agent-terminal-mode-map
  :doc "Keymap of `herdr-agent-terminal-mode'.")

(define-minor-mode herdr-agent-terminal-mode
  "Reach the agent a herdr terminal shows from the terminal itself.
On in every buffer herdr attaches a terminal to.  Evil's normal state
gets `m' for `herdr-message-send-here', `ESC' for
`herdr-agent-escape-here', `C-<backspace>' for `herdr-agent-rewind-here',
`D' for `herdr-agent-detach-here' and `X' for `herdr-agent-close-here';
normal and insert state get `C-r' for `herdr-agent-history-here'; and
operator and visual state the text objects `i m' and `a m' for a block
of the conversation and `i t' and `a t' for a tool's output in it; see
`herdr-agent-text-objects'."
  :group 'herdr
  :keymap herdr-agent-terminal-mode-map)

(defvar herdr-agent--evil-set-up nil
  "Non-nil once `herdr-agent-evil-setup' has run.")

(defun herdr-agent--terminal-mode (buffer)
  "Turn on `herdr-agent-terminal-mode' in BUFFER, a herdr terminal.
The first terminal claimed with evil loaded binds the mode's evil keys."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (herdr-agent-terminal-mode 1)
      (when (featurep 'evil)
        (unless herdr-agent--evil-set-up
          (herdr-agent-evil-setup)
          (setq herdr-agent--evil-set-up t))
        (evil-normalize-keymaps)))))

(add-hook 'herdr-buffer-functions #'herdr-agent--terminal-mode)

(declare-function evil-range "ext:evil-common" (beg end &optional type &rest properties))
(declare-function evil-define-key* "ext:evil-core" (state keymap key def &rest bindings))
(declare-function evil-normalize-keymaps "ext:evil-core" (&optional state))
(declare-function evil-insert-state "ext:evil-states" (&optional arg))
(declare-function evil-make-intercept-map "ext:evil-core" (keymap &optional state aux))

(defun herdr-agent--range (inner output type)
  "Return the evil range of the block at point, INNER or whole, OUTPUT or all.
TYPE is the type the operator asked for, else the text is charwise."
  (pcase (herdr-agent-block-bounds inner output)
    (`(,beg . ,end) (evil-range beg end (or type 'exclusive)))
    (_ (user-error "No %s at point" (if output "tool output" "message")))))

(defconst herdr-agent-text-objects
  '((herdr-agent-inner-message "i m" t nil)
    (herdr-agent-a-message "a m" nil nil)
    (herdr-agent-inner-output "i t" t t)
    (herdr-agent-a-output "a t" nil t))
  "An agent terminal's text objects: command, key, inner, tool output.")

(defun herdr-agent-evil-setup ()
  "Bind an agent terminal's keys in evil's states.
They go on `herdr-agent-terminal-mode-map' alone, so other terminals
keep evil's `m' and its tag objects.  Its normal and insert states
intercept, ahead of `evil-ghostel-mode', which binds these keys too.
Run once evil is loaded, since a text object is made by evil's macro."
  (evil-define-key* 'normal herdr-agent-terminal-mode-map
                    (kbd "m") #'herdr-message-send-here
                    [escape] #'herdr-agent-escape-here
                    (kbd "C-<backspace>") #'herdr-agent-rewind-here
                    (kbd "D") #'herdr-agent-detach-here
                    (kbd "X") #'herdr-agent-close-here)
  (evil-define-key* '(normal insert) herdr-agent-terminal-mode-map
                    (kbd "C-r") #'herdr-agent-history-here)
  (dolist (state '(normal insert))
    (evil-make-intercept-map herdr-agent-terminal-mode-map state t))
  (pcase-dolist (`(,name ,key ,inner ,output) herdr-agent-text-objects)
    (eval (list 'evil-define-text-object name '(_count &optional _beg _end type)
                (format "Select %s the %s at point."
                        (if inner "inside" "all of")
                        (if output "tool output" "message"))
                `(herdr-agent--range ,inner ,output type))
          t)
    (evil-define-key* '(operator visual) herdr-agent-terminal-mode-map
                      (kbd key) name)))

(provide 'herdr-agent)
;;; herdr-agent.el ends here
