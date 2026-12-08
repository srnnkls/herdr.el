;;; herdr-core.el --- Socket client for the herdr API -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: terminals, tools, processes
;; URL: https://github.com/srnnkls/herdr.el

;;; Commentary:

;; Request/response and subscription plumbing for herdr's newline-delimited
;; JSON socket API.  The generated wrappers in herdr-api.el and the commands
;; in herdr.el sit on top of this.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function projectile-project-root "ext:projectile" (&optional dir))
(declare-function project-current "project" (&optional maybe-prompt directory))
(declare-function project-root "project" (project))

(defgroup herdr nil
  "Control herdr terminal workspaces from Emacs."
  :group 'external
  :prefix "herdr-")

(defcustom herdr-executable "hc"
  "Name of, or path to, the herdr-core executable."
  :type 'string)

(defcustom herdr-socket-path nil
  "Path to the herdr-core JSON API socket.
When nil the path is $HC_SOCKET, else derived from `herdr-session'
and the herdr-core state directory."
  :type '(choice (const :tag "Derive from session" nil) file))

(defcustom herdr-session 'shared
  "Which herdr server Emacs talks to.
`shared' uses the default session - the one a bare `herdr' attaches to -
so Emacs sessions sit next to the terminal ones in the herdr UI.
`emacs' keeps Emacs on a session of its own, named by
`herdr-emacs-session-name', leaving the shared session to hand-run
agents.  A string names a session directly."
  :type '(choice (const :tag "Shared default session" shared)
                 (const :tag "Session of its own" emacs)
                 (string :tag "Named session")))

(defcustom herdr-emacs-session-name "emacs"
  "Name of the session `herdr-session' set to `emacs' uses."
  :type 'string)

(defcustom herdr-project-sessions nil
  "Projects assigned to a herdr session, as (PROJECT-ROOT . SESSION).
This is the explicit half of session routing; `herdr-assign-project'
and `herdr-assign-project-session' maintain it.  SESSION takes the
values `herdr-session' does.

  (setq herdr-project-sessions
        \\='((\"~/work/backend\" . \"work\")
          (\"~/src/herdr.el\" . \"private\")))"
  :type '(alist :key-type directory
                :value-type (choice (const shared) (const emacs) string)))

(defcustom herdr-session-alist nil
  "Rules deriving a herdr session for projects nothing was assigned to.
Each entry is (MATCHER . SESSION).  MATCHER is a directory whose tree
the rule covers, or a function called with a directory that returns
non-nil when the rule applies.  The first matching rule wins;
`herdr-session' is the answer when none do.

  (setq herdr-session-alist
        \\='((\"~/work\" . \"work\")
          (\"~/src\"  . \"private\")))"
  :type '(alist :key-type (choice directory function)
                :value-type (choice (const shared) (const emacs) string)))

(defcustom herdr-state-file (locate-user-emacs-file "herdr/project-sessions.eld")
  "File the assignments made with `herdr-assign-project' persist in.
Point this at your setup's durable state directory - Doom's
`doom-state-dir', say - since `locate-user-emacs-file' lands in the
cache directory there.  Assignments written in configuration through
`herdr-project-sessions' need no file and win over the stored ones."
  :type 'file)

(defcustom herdr-project-root-function #'herdr-project-root
  "Function returning the project root a directory belongs to, or nil.
The default asks projectile, then project.el."
  :type 'function)

(defcustom herdr-auto-start-server t
  "Whether Emacs starts a headless herdr server when none is running."
  :type 'boolean)

(defcustom herdr-server-start-timeout 15.0
  "Seconds to wait for a herdr server Emacs started to answer."
  :type 'number)

(defcustom herdr-request-timeout 5.0
  "Seconds to wait for a response from the herdr API socket.
Bind this around calls that wait on the server, such as
`herdr-api-agent-wait' or `herdr-api-pane-wait-for-output'."
  :type 'number)

(defcustom herdr-discovery-rounds 4
  "How many times `herdr-prefetch-rounds' reruns its function per server.
Each rerun follows the answers to the lookups the run before recorded,
so a server needs one for every step of discovery its readers take."
  :type 'natnum)

(define-error 'herdr-error "herdr error")
(define-error 'herdr-api-error "herdr API error" 'herdr-error)

(defvar herdr--request-counter 0)

(defun herdr-session-name (&optional session)
  "Return the name of SESSION, or nil when it is the default one.
SESSION defaults to `herdr-session' and takes the same values."
  (pcase (or session herdr-session)
    ((or 'nil 'shared) nil)
    ('emacs herdr-emacs-session-name)
    ((and (pred stringp) name) name)
    (other (signal 'herdr-error (list (format "invalid herdr session: %S" other))))))

(defun herdr-project-root (&optional directory)
  "Return the root of the project holding DIRECTORY, or nil.
Asks projectile when it is loaded, otherwise project.el."
  (let ((default-directory (file-name-as-directory
                            (expand-file-name (or directory default-directory)))))
    (or (and (featurep 'projectile)
             (fboundp 'projectile-project-root)
             (projectile-project-root))
        (and (require 'project nil t)
             (when-let* ((project (project-current)))
               (project-root project))))))

(defvar herdr--directory-identities nil
  "Directory identities read inside `herdr-with-directory-cache', or nil.")

(defmacro herdr-with-directory-cache (&rest body)
  "Run BODY reading each directory's identity from disk once."
  (declare (indent 0) (debug t))
  `(let ((herdr--directory-identities (or herdr--directory-identities
                                          (make-hash-table :test #'equal))))
     ,@body))

(defun herdr--directory-identity (directory)
  "Return the device and inode of DIRECTORY, or nil when it is not one."
  (let ((read (lambda ()
                (when-let* ((attributes (file-attributes (file-truename directory)))
                            ((eq (file-attribute-type attributes) t)))
                  (cons (file-attribute-device-number attributes)
                        (file-attribute-inode-number attributes))))))
    (if (not herdr--directory-identities)
        (funcall read)
      (let ((identity (gethash directory herdr--directory-identities 'herdr--none)))
        (if (eq identity 'herdr--none)
            (puthash directory (funcall read) herdr--directory-identities)
          identity)))))

(defun herdr--same-directory-p (a b)
  "Return non-nil when A and B name the same directory.
Compares by name so assignments survive directories that are not on
disk right now, and by identity when both are."
  (let ((a (file-name-as-directory (expand-file-name a)))
        (b (file-name-as-directory (expand-file-name b))))
    (or (string-equal a b)
        (when-let* ((identity (herdr--directory-identity a)))
          (equal identity (herdr--directory-identity b))))))

(defvar herdr--stored-assignments nil
  "Cons of the state file last read and the assignments it held.")

(defun herdr--read-state-file ()
  "Return the assignments in `herdr-state-file', or nil when it has none."
  (when (and herdr-state-file (file-readable-p herdr-state-file))
    (with-temp-buffer
      (insert-file-contents herdr-state-file)
      (condition-case nil
          (let ((stored (read (current-buffer))))
            (and (listp stored) stored))
        (error nil)))))

(defun herdr-stored-assignments ()
  "Return the assignments saved in `herdr-state-file'.
The file is read again whenever `herdr-state-file' names another one."
  (unless (equal (car herdr--stored-assignments) herdr-state-file)
    (setq herdr--stored-assignments (cons herdr-state-file (herdr--read-state-file))))
  (cdr herdr--stored-assignments))

(defun herdr-save-assignments ()
  "Write the stored assignments to `herdr-state-file'."
  (when herdr-state-file
    (make-directory (file-name-directory herdr-state-file) t)
    (with-temp-file herdr-state-file
      (let ((print-length nil) (print-level nil))
        (prin1 (herdr-stored-assignments) (current-buffer))
        (insert "\n")))
    herdr-state-file))

(defun herdr-project-assignments ()
  "Return every project assignment, configured ones before stored ones."
  (append herdr-project-sessions (herdr-stored-assignments)))

(defun herdr-project-session (&optional directory)
  "Return the session DIRECTORY's project was assigned to, or nil.
An assignment matches its project root, and otherwise the deepest
assigned root the directory sits under, so a root that projectile and
project.el disagree about still resolves."
  (when-let* ((assignments (herdr-project-assignments)))
    (let* ((directory (expand-file-name (or directory default-directory)))
           (root (funcall herdr-project-root-function directory))
           (covering (cl-sort (cl-remove-if-not
                               (lambda (assignment)
                                 (herdr--directory-covers-p (car assignment) directory))
                               (copy-sequence assignments))
                              #'> :key (lambda (assignment) (length (car assignment))))))
      (or (when root
            (cdr (cl-find-if (lambda (assignment)
                               (herdr--same-directory-p (car assignment) root))
                             assignments)))
          (cdar covering)))))

(defun herdr--directory-covers-p (parent directory)
  "Return non-nil when DIRECTORY is PARENT or below it.
Compares by name, so a rule covers directories that are not checked
out yet."
  (string-prefix-p (file-name-as-directory (expand-file-name parent))
                   (file-name-as-directory (expand-file-name directory))))

(defun herdr--derived-session (directory)
  "Return the session `herdr-session-alist' derives for DIRECTORY, or nil."
  (cdr (cl-find-if
        (lambda (rule)
          (let ((matcher (car rule)))
            (if (functionp matcher)
                (funcall matcher directory)
              (herdr--directory-covers-p matcher directory))))
        herdr-session-alist)))

(defun herdr-session-for (&optional directory)
  "Return the herdr session DIRECTORY belongs to.
An assignment in `herdr-project-sessions' wins, then a rule in
`herdr-session-alist', then `herdr-session'."
  (let ((directory (expand-file-name (or directory default-directory))))
    (or (herdr-project-session directory)
        (herdr--derived-session directory)
        herdr-session)))

(defun herdr-assign-project (root session &optional no-save)
  "Assign the project at ROOT to herdr SESSION.
A nil SESSION drops the assignment.  The store is written to
`herdr-state-file' unless NO-SAVE is non-nil.  Returns SESSION."
  (let* ((root (file-name-as-directory (expand-file-name root)))
         (assignments (cl-remove-if (lambda (assignment)
                                      (herdr--same-directory-p (car assignment) root))
                                    (herdr-stored-assignments))))
    (when session (push (cons root session) assignments))
    (setq herdr--stored-assignments (cons herdr-state-file assignments))
    (unless no-save (herdr-save-assignments))
    session))

(defmacro herdr-with-session (session &rest body)
  "Run BODY talking to SESSION.
A nil SESSION leaves the current choice alone, so callers can pass
whatever an entry carries."
  (declare (indent 1) (debug (form body)))
  (let ((value (make-symbol "session"))
        (current (make-symbol "current-session")))
    `(let* ((,value ,session)
            (,current herdr-session)
            (herdr-session (or ,value ,current))
            (herdr-socket-path (if (and ,value (not (equal ,value ,current)))
                                   nil
                                 herdr-socket-path)))
       ,@body)))

(defun herdr-known-sessions ()
  "Return every session Emacs may talk to, `herdr-session' first."
  (delete-dups (append (list herdr-session)
                       (mapcar #'cdr (herdr-project-assignments))
                       (mapcar #'cdr herdr-session-alist))))

(defun herdr-socket-file ()
  "Return the path of the herdr-core JSON API socket."
  (or herdr-socket-path
      (let ((hc-socket (getenv "HC_SOCKET")))
        (and hc-socket (not (string-empty-p hc-socket)) hc-socket))
      (let ((session (or (herdr-session-name) "default")))
        (expand-file-name
         (concat session ".sock")
         (expand-file-name
          session
          (expand-file-name "herdr-core"
                            (or (getenv "XDG_STATE_HOME")
                                (expand-file-name "~/.local/state"))))))))

(defvar herdr--server-keys (make-hash-table :test #'equal)
  "Canonical server keys of the sockets that existed when last resolved.")

(defun herdr-server-key ()
  "Return the canonical identity of the herdr server in scope.
The identity of a socket that exists is resolved once and remembered
for as long as it goes on existing."
  (let ((socket (expand-file-name (herdr-socket-file))))
    (if (file-exists-p socket)
        (or (gethash socket herdr--server-keys)
            (puthash socket (herdr--resolve-server-key socket) herdr--server-keys))
      (remhash socket herdr--server-keys)
      (herdr--resolve-server-key socket))))

(defun herdr--resolve-server-key (socket)
  "Return the canonical identity of the server listening on SOCKET."
  (let ((parent (file-name-directory socket))
        (basename (file-name-nondirectory socket)))
    (if-let* ((target (file-symlink-p socket)))
        (file-truename (expand-file-name target parent))
      (if (file-exists-p socket)
          (file-truename socket)
        (expand-file-name basename (file-truename parent))))))

(defun herdr-session-server-key (session)
  "Return the canonical identity of the server SESSION is served by.
A session designator and an explicit `herdr-socket-path' both name a
server, and the designator is the one that answers here, so a caller
holding a session never reads the socket another scope left behind."
  (let ((herdr-session session)
        (herdr-socket-path nil))
    (herdr-server-key)))

(defun herdr-process-environment ()
  "Return `process-environment' pointing hc at the core Emacs talks to."
  (cons (format "HC_SOCKET=%s" (herdr-socket-file)) process-environment))

(defun herdr--params (pairs)
  "Return PAIRS without the entries whose value is nil.
Pass `:false' or `:null' to send those JSON values explicitly."
  (cl-remove-if-not #'cdr pairs))

(defun herdr--connect ()
  "Open a connection to the herdr API socket."
  (let ((path (herdr-socket-file)))
    (unless (file-exists-p path)
      (signal 'herdr-error (list (format "no herdr socket at %s" path))))
    (let ((buffer (generate-new-buffer " *herdr-api*")))
      (condition-case err
          (make-network-process :name "herdr-api"
                                :family 'local
                                :service path
                                :coding 'utf-8-unix
                                :noquery t
                                :buffer buffer)
        (file-error
         (kill-buffer buffer)
         (signal 'herdr-error
                 (list (format "cannot reach herdr at %s: %s"
                               path (error-message-string err)))))))))

(defun herdr--payload (method params)
  "Return the request line sending METHOD with PARAMS."
  (concat (json-serialize `((id . ,(format "emacs:%d" (cl-incf herdr--request-counter)))
                            (method . ,method)
                            (params . ,params)))
          "\n"))

(defun herdr--error-code (error)
  "Return the code of the API ERROR: its stable `data.kind', else `code'."
  (or (alist-get 'kind (alist-get 'data error)) (alist-get 'code error)))

(defun herdr--decode (line)
  "Return the parsed herdr response LINE."
  (json-parse-string line :object-type 'alist :array-type 'list
                     :null-object nil :false-object nil))

(defun herdr--await (proc)
  "Wait briefly for output from PROC alone, running no timers.
Nothing else runs meanwhile, so one request never starts another inside it."
  (accept-process-output proc 0.05 nil 1))

(defun herdr--read-line (proc timeout)
  "Read one newline-terminated response line from PROC within TIMEOUT seconds."
  (let ((deadline (+ (float-time) timeout))
        (line nil))
    (while (not line)
      (with-current-buffer (process-buffer proc)
        (goto-char (point-min))
        (cond
         ((search-forward "\n" nil t)
          (setq line (buffer-substring-no-properties (point-min) (1- (point)))))
         ((> (float-time) deadline)
          (signal 'herdr-error (list "Timed out waiting for herdr response")))
         ((not (process-live-p proc))
          (signal 'herdr-error (list "Connection closed by herdr without a response")))
         (t (herdr--await proc)))))
    line))

(defvar herdr--request-cache nil
  "Answers to reads made inside `herdr-with-request-cache', or nil outside.")

(defmacro herdr-with-request-cache (&rest body)
  "Run BODY asking each server every read once.
A read repeated inside BODY, here or in a nested form, gets the answer
the first one got, shared rather than copied, so nothing inside BODY may
modify an answer; any other request forgets them all, so a read after a
change sees it."
  (declare (indent 0) (debug t))
  `(let ((herdr--request-cache (or herdr--request-cache
                                   (make-hash-table :test #'equal))))
     ,@body))

(defvar herdr--request-recording nil
  "The `herdr-prefetch-rounds' call whose run is in progress, or nil.
Inside a run a lookup the call has no answer for is recorded and
answered as unreachable, and a write is queued for after the run,
instead of either being sent and waited on.")

(defvar herdr--request-missed nil
  "Set non-nil when a round answers a lookup its own answers lack.
Bind it around a lookup to learn whether the answer is one to keep.")

(defun herdr--read-method-p (method)
  "Return non-nil when METHOD only reads herdr's state."
  (or (member method '("server.status" "terminal.get" "terminal.read"))
      (string-suffix-p ".list" method)))

(defconst herdr--write-methods
  '("doc.set" "events.subscribe" "file.edit" "file.write"
    "machine.add" "machine.connect" "machine.rename" "machine.rm"
    "server.restart" "server.stop"
    "terminal.attach" "terminal.interrupt" "terminal.keep" "terminal.keys"
    "terminal.kill" "terminal.label" "terminal.put" "terminal.put_abort"
    "terminal.put_begin" "terminal.put_chunk" "terminal.put_finish"
    "terminal.rm" "terminal.run" "terminal.send")
  "The herdr-core methods that change its state.")

(defun herdr--lookup-method-p (method)
  "Return non-nil when a round records METHOD as a lookup, not a write.
Every method but the `herdr--write-methods' is a lookup."
  (not (member method herdr--write-methods)))

(defun herdr-request (method &optional params timeout)
  "Send METHOD with PARAMS to herdr and return the result alist.
PARAMS is an alist with symbol keys.  TIMEOUT defaults to
`herdr-request-timeout'.  Signals `herdr-api-error' when herdr
answers with an error, and `herdr-error' when it cannot be reached.
Inside `herdr-with-request-cache' a repeated read is answered from the
cache.  Inside a `herdr-prefetch-rounds' run nothing is sent: a lookup
is answered from the round, and a write is queued and answered nil."
  (cond
   (herdr--request-recording
    (herdr--round-request method params timeout))
   ((not herdr--request-cache)
    (herdr--send-request method params timeout))
   ((not (herdr--read-method-p method))
    (clrhash herdr--request-cache)
    (herdr--send-request method params timeout))
   (t
    (let* ((key (list (herdr-socket-file) method params))
           (cached (gethash key herdr--request-cache 'herdr--none)))
      (if (eq cached 'herdr--none)
          (puthash key (herdr--send-request method params timeout)
                   herdr--request-cache)
        cached)))))

(defun herdr--close (proc)
  "Close the request connection PROC and its buffer."
  (let ((buffer (process-buffer proc))
        (inhibit-redisplay t))
    (delete-process proc)
    (when (buffer-live-p buffer) (kill-buffer buffer))))

(defun herdr-request-async (method params callback &optional errback timeout)
  "Send METHOD with PARAMS to herdr and return without waiting for it.
CALLBACK is called with the result once herdr answers.  ERRBACK is
called with the error as `condition-case' would see it when herdr
answers with one, cannot be reached, or stays silent for TIMEOUT
seconds, by default `herdr-request-timeout'."
  (condition-case err
      (let* ((proc (herdr--connect))
             (done nil)
             (timer nil)
             (finish (lambda (function argument)
                       (unless done
                         (setq done t)
                         (when timer (cancel-timer timer))
                         (herdr--close proc)
                         (when function (funcall function argument))))))
        (set-process-filter
         proc
         (lambda (proc output)
           (when-let* ((buffer (process-buffer proc))
                       ((buffer-live-p buffer))
                       (line (with-current-buffer buffer
                               (goto-char (point-max))
                               (insert output)
                               (goto-char (point-min))
                               (when (search-forward "\n" nil t)
                                 (buffer-substring-no-properties
                                  (point-min) (1- (point)))))))
             (pcase (condition-case parse-error (herdr--decode line)
                      (json-parse-error (list 'invalid parse-error)))
               (`(invalid ,parse-error)
                (funcall finish errback
                         (list 'herdr-error (error-message-string parse-error))))
               (response
                (if-let* ((error (alist-get 'error response)))
                    (funcall finish errback
                             (list 'herdr-api-error (herdr--error-code error)
                                   (alist-get 'message error)))
                  (funcall finish callback (alist-get 'result response))))))))
        (set-process-sentinel
         proc
         (lambda (_proc _event)
           (funcall finish errback
                    '(herdr-error "Connection closed by herdr without a response"))))
        (setq timer (run-with-timer
                     (or timeout herdr-request-timeout) nil
                     (lambda ()
                       (funcall finish errback
                                '(herdr-error "Timed out waiting for herdr response")))))
        (process-send-string proc (herdr--payload method params))
        proc)
    (herdr-error
     (when errback (funcall errback err))
     nil)))

(defun herdr-prefetch (keys callback)
  "Ask herdr every read in KEYS at once, then call CALLBACK without waiting.
KEYS are keys of a `herdr-with-request-cache' table.  CALLBACK gets such
a table holding the answers that came back; a read that failed is left
out, so asking it again inside the cache goes to herdr.  CALLBACK runs
even when sending a read signals, since a caller waits for it."
  (let ((answers (make-hash-table :test #'equal))
        (pending (length keys)))
    (if (zerop pending)
        (funcall callback answers)
      (dolist (key keys)
        (pcase-let* ((`(,socket ,method ,params) key)
                     (herdr-socket-path socket)
                     (settled nil)
                     (settle (lambda (answered result)
                               (unless settled
                                 (setq settled t)
                                 (when answered (puthash key result answers))
                                 (when (zerop (cl-decf pending))
                                   (funcall callback answers))))))
          (condition-case nil
              (herdr-request-async method params
                                   (lambda (result) (funcall settle t result))
                                   (lambda (_error) (funcall settle nil nil)))
            (error (funcall settle nil nil))))))))

(make-obsolete 'herdr-prefetch 'herdr-prefetch-rounds "0.1.0")

(defvar herdr--repository-roots (make-hash-table :test #'equal)
  "Repository root of each directory one was asked for.
A directory does not change repository, and a dashboard asks once per
row per refresh, which is a git subprocess each without this.")

(defun herdr--repository-key (directory)
  "Return DIRECTORY as a key of `herdr--repository-roots'.
Return nil when DIRECTORY is not an accessible directory."
  (when (and directory (file-accessible-directory-p directory))
    (file-name-as-directory (expand-file-name directory))))

(defun herdr--remember-repository-root (key common)
  "Record and return the main checkout of the directory KEY.
KEY is a `herdr--repository-key'; COMMON is the line git prints for
`rev-parse --git-common-dir' there, or nil when it printed none.  The
main checkout is the directory holding the common git directory."
  (puthash key
           (when common
             (directory-file-name
              (file-name-directory
               (directory-file-name (expand-file-name common key)))))
           herdr--repository-roots))

(defun herdr-repository-root-async (directory callback &optional errback)
  "Call CALLBACK with `herdr-repository-root' of DIRECTORY, without waiting.
Git runs as an asynchronous process, and its answer is recorded where
`herdr-repository-root' finds it.  A git that does not answer within
`herdr-request-timeout' is killed and answers nil, recording nothing.
ERRBACK is called with the error instead, as `condition-case' would see
it, when git cannot be started."
  (let* ((key (herdr--repository-key directory))
         (cached (if key (gethash key herdr--repository-roots 'missing))))
    (if (not (eq cached 'missing))
        (funcall callback cached)
      (let ((buffer (generate-new-buffer " *herdr-git*" t))
            (default-directory key)
            process timer done)
        (condition-case err
            (let ((finish
                   (lambda (exited)
                     (unless done
                       (setq done t)
                       (cancel-timer timer)
                       (let ((line (when (and exited (eq 0 (process-exit-status process)))
                                     (with-current-buffer buffer
                                       (string-trim (buffer-string))))))
                         (delete-process process)
                         (kill-buffer buffer)
                         (funcall callback
                                  (when exited
                                    (herdr--remember-repository-root
                                     key (unless (member line '(nil "")) line)))))))))
              (setq process (make-process
                             :name "herdr-git"
                             :buffer buffer
                             :command '("git" "rev-parse" "--git-common-dir")
                             :connection-type 'pipe
                             :noquery t
                             :file-handler t
                             :sentinel (lambda (proc _event)
                                         (unless (process-live-p proc)
                                           (funcall finish t))))
                    timer (run-with-timer herdr-request-timeout nil finish nil)))
          (error
           (kill-buffer buffer)
           (when errback (funcall errback err))))))))

(cl-defstruct (herdr--rounds (:constructor herdr--rounds-create)
                             (:copier nil))
  "One `herdr-prefetch-rounds' call."
  function callback errback previous value
  (state nil :documentation "nil between runs, `running', `again' when a
batch settled during the run, or `done' once the call has settled.")
  (answers (make-hash-table :test #'equal)
           :documentation "Each lookup's answer, or (herdr--failed . ERROR).")
  (in-flight (make-hash-table :test #'equal)
             :documentation "Each lookup out, mapped to (SERVER . FOLLOWERS):
FOLLOWERS are later calls' settle functions waiting on the same answer.")
  (outstanding (make-hash-table :test #'equal)
               :documentation "Lookups of each server's batch still out.")
  (batches (make-hash-table :test #'equal)
           :documentation "Batches sent to each server.")
  (queued (make-hash-table :test #'equal)
          :documentation "Keys of the work already queued for after a run.")
  (misses nil :documentation "(KEY SERVER FETCH) of each lookup the run lacked.")
  (after nil :documentation "Work queued during the run, newest first."))

(defun herdr-prefetch-rounds (function callback &optional errback previous)
  "Run FUNCTION in rounds that fetch what it misses, without waiting.
FUNCTION is called with no arguments under a recording request cache:
a lookup it makes is answered from the round's answers, and one they
lack is recorded and answered as unreachable; a write is queued and
sent after the run.  The recorded lookups are fetched per server, and
FUNCTION runs again as each server's answers settle, at most
`herdr-discovery-rounds' times per server.  CALLBACK is called with
FUNCTION's last value once every server has settled or used up its
rounds.  When a run of FUNCTION signals, ERRBACK is called with the
error instead, as `condition-case' would see it, and no further run
follows: the call settles exactly once, through one or the other.
A lookup that failed is not asked again within the call.  PREVIOUS,
the handle an earlier call returned, and the calls it still follows
answer a lookup this call has out; a lookup PREVIOUS still has out is
followed instead of sent again.  Return this call's handle."
  (let ((rounds (herdr--rounds-create :function function :callback callback
                                      :errback errback :previous previous)))
    (herdr--round-run rounds)
    rounds))

(defun herdr--round-sendable-p (rounds server)
  "Return non-nil when ROUNDS can still send SERVER a batch.
The running-session list, SERVER `sessions', is fetched outside the
per-server budget; the git roots, SERVER `roots', have a budget of
their own."
  (and (not (eq (herdr--rounds-state rounds) 'done))
       (or (eq server 'sessions)
           (< (gethash server (herdr--rounds-batches rounds) 0)
              herdr-discovery-rounds))))

(defun herdr--round-lookup (key server fetch)
  "Answer the lookup KEY in the run in progress, recording it when missing.
SERVER is the server KEY is asked of, `sessions' for the running-
session list, or `roots' for a git root.  FETCH is called with a
callback and an errback to fetch the answer.  A lookup that failed
signals its error again.  A missing one that is out, or can still be
sent, is answered from the previous call when that holds an answer;
otherwise it signals `herdr-error' as an unreachable herdr does."
  (let* ((rounds herdr--request-recording)
         (answer (gethash key (herdr--rounds-answers rounds) 'herdr--none)))
    (pcase answer
      (`(herdr--failed . ,error) (signal (car error) (cdr error)))
      ('herdr--none
       (setq herdr--request-missed t)
       (let* ((out (gethash key (herdr--rounds-in-flight rounds)))
              (pending (or out (herdr--round-sendable-p rounds server)))
              (earlier (if pending
                           (herdr--round-earlier-answer rounds key)
                         'herdr--none)))
         (unless (or out (assoc key (herdr--rounds-misses rounds)))
           (push (list key server fetch) (herdr--rounds-misses rounds)))
         (if (eq earlier 'herdr--none)
             (signal 'herdr-error (list "herdr has not answered yet"))
           earlier)))
      (_ answer))))

(defun herdr--round-earlier-answer (rounds key)
  "Return the answer to KEY the calls before ROUNDS got, or `herdr--none'.
The latest call holding an answer that did not fail gives it."
  (let ((previous (herdr--rounds-previous rounds))
        (answer 'herdr--none))
    (while (and previous (eq answer 'herdr--none))
      (setq answer (gethash key (herdr--rounds-answers previous) 'herdr--none))
      (when (eq (car-safe answer) 'herdr--failed)
        (setq answer 'herdr--none))
      (setq previous (herdr--rounds-previous previous)))
    answer))

(defun herdr--round-request (method params timeout)
  "Answer METHOD with PARAMS in the run in progress, as `herdr-request' would.
A lookup goes through `herdr--round-lookup'; any other method is a
write, sent with TIMEOUT once the run is over and answered nil."
  (let* ((socket (herdr-socket-file))
         (key (list socket method params))
         (send (lambda (callback errback)
                 (let ((herdr-socket-path socket))
                   (herdr-request-async method params callback errback timeout)))))
    (if (herdr--lookup-method-p method)
        (herdr--round-lookup key socket send)
      (herdr--after-run key (lambda () (funcall send #'ignore #'ignore))))))

(defun herdr--after-run (key function)
  "Call FUNCTION once the run in progress is over, and return nil.
Work queued under an equal KEY earlier in the same call is not queued
again.  Once the call has settled FUNCTION is called at once."
  (let ((rounds herdr--request-recording))
    (unless (gethash key (herdr--rounds-queued rounds))
      (puthash key t (herdr--rounds-queued rounds))
      (if (eq (herdr--rounds-state rounds) 'done)
          (funcall function)
        (push function (herdr--rounds-after rounds))))
    nil))

(defun herdr--round-run (rounds)
  "Run ROUNDS' function, send what it queued and lacked, and settle when due.
A run asked for while one is in progress follows it."
  (pcase (herdr--rounds-state rounds)
    ((or 'running 'again) (setf (herdr--rounds-state rounds) 'again))
    ('done nil)
    (_
     (let (failure)
       (while (progn
                (setf (herdr--rounds-state rounds) 'running
                      (herdr--rounds-misses rounds) nil
                      (herdr--rounds-after rounds) nil)
                (condition-case error
                    (progn
                      (setf (herdr--rounds-value rounds)
                            (let ((herdr--request-recording rounds)
                                  (herdr--request-missed nil))
                              (funcall (herdr--rounds-function rounds))))
                      (mapc #'funcall (reverse (herdr--rounds-after rounds)))
                      (herdr--round-send rounds))
                  (error (setq failure error)))
                (and (not failure) (eq (herdr--rounds-state rounds) 'again))))
       (cond
        (failure
         (herdr--round-finish rounds)
         (when (herdr--rounds-errback rounds)
           (funcall (herdr--rounds-errback rounds) failure)))
        ((zerop (hash-table-count (herdr--rounds-in-flight rounds)))
         (herdr--round-finish rounds)
         (funcall (herdr--rounds-callback rounds) (herdr--rounds-value rounds)))
        (t (setf (herdr--rounds-state rounds) nil)))))))

(defun herdr--round-finish (rounds)
  "Mark ROUNDS settled, letting go of the call it followed."
  (setf (herdr--rounds-state rounds) 'done
        (herdr--rounds-previous rounds) nil))

(defun herdr--round-send (rounds)
  "Fetch the lookups ROUNDS' last run lacked, one batch per idle server.
The running-session list goes out first, and every server waits for it."
  (let* ((misses (reverse (herdr--rounds-misses rounds)))
         (sessions (cl-remove-if-not (lambda (miss) (eq (nth 1 miss) 'sessions)) misses)))
    (if (or sessions (< 0 (gethash 'sessions (herdr--rounds-outstanding rounds) 0)))
        (herdr--round-send-batch rounds 'sessions sessions)
      (dolist (server (delete-dups (mapcar #'cadr misses)))
        (when (and (zerop (gethash server (herdr--rounds-outstanding rounds) 0))
                   (herdr--round-sendable-p rounds server))
          (puthash server (1+ (gethash server (herdr--rounds-batches rounds) 0))
                   (herdr--rounds-batches rounds))
          (herdr--round-send-batch
           rounds server
           (cl-remove-if-not (lambda (miss) (equal (nth 1 miss) server)) misses)))))))

(defun herdr--round-send-batch (rounds server misses)
  "Fetch MISSES for ROUNDS as SERVER's batch.
A lookup the previous call still has out is not sent again: this call
follows that call's answer."
  (let ((previous (herdr--rounds-previous rounds)))
    (puthash server (+ (length misses) (gethash server (herdr--rounds-outstanding rounds) 0))
             (herdr--rounds-outstanding rounds))
    (dolist (miss misses)
      (puthash (car miss) (list server) (herdr--rounds-in-flight rounds)))
    (pcase-dolist (`(,key ,_server ,fetch) misses)
      (let ((settle (lambda (failure answer)
                      (herdr--round-settle rounds key server failure answer))))
        (if-let* ((out (and previous
                            (gethash key (herdr--rounds-in-flight previous)))))
            (setcdr out (cons settle (cdr out)))
          (condition-case error
              (funcall fetch
                       (lambda (answer) (funcall settle nil answer))
                       (lambda (error) (funcall settle error nil)))
            (error (funcall settle error nil))))))))

(defun herdr--round-settle (rounds key server failure answer)
  "Record ANSWER to KEY in ROUNDS, or FAILURE, and pass it on to followers.
Run ROUNDS again once SERVER's batch is all in.  A follower that signals
holds up neither the other followers nor that run: the first such error
is signaled again once they are done."
  (when-let* ((out (gethash key (herdr--rounds-in-flight rounds))))
    (remhash key (herdr--rounds-in-flight rounds))
    (puthash key (if failure (cons 'herdr--failed failure) answer)
             (herdr--rounds-answers rounds))
    (let ((batch-in (zerop (puthash server
                                    (1- (gethash server (herdr--rounds-outstanding rounds)))
                                    (herdr--rounds-outstanding rounds))))
          (follower-error nil))
      (dolist (follow (reverse (cdr out)))
        (condition-case error
            (funcall follow failure answer)
          (error (unless follower-error (setq follower-error error)))))
      (when batch-in
        (herdr--round-run rounds))
      (when follower-error
        (signal (car follower-error) (cdr follower-error))))))

(defun herdr--send-request (method params timeout)
  "Send METHOD with PARAMS to herdr and return its result within TIMEOUT."
  (let ((proc (herdr--connect)))
    (unwind-protect
        (progn
          (process-send-string proc (herdr--payload method params))
          (let ((response (herdr--decode
                           (herdr--read-line proc (or timeout herdr-request-timeout)))))
            (when-let* ((err (alist-get 'error response)))
              (signal 'herdr-api-error
                      (list (herdr--error-code err) (alist-get 'message err))))
            (alist-get 'result response)))
      (herdr--close proc))))

(defun herdr-available-p ()
  "Return non-nil when a herdr-core server answers on the API socket."
  (condition-case nil
      (and (herdr-request "server.status") t)
    (herdr-error nil)))

(defun herdr-start-server (&optional directory)
  "Start a herdr-core server and wait for it to answer.
Returns non-nil once it does.  The server is detached from Emacs, so
it outlives this session the way a herdr server started from a shell
does.  It runs in DIRECTORY, the home directory by default, with the
global environment, so no buffer-local project environment reaches its
panes."
  (unless (executable-find herdr-executable)
    (signal 'herdr-error
            (list (format "herdr executable not found: %s" herdr-executable))))
  (let ((command (format "%s >/dev/null 2>&1 &"
                         (mapconcat #'shell-quote-argument
                                    (list herdr-executable "server" "start")
                                    " ")))
        (default-directory (file-name-as-directory
                            (expand-file-name (or directory "~/"))))
        (process-environment
         (let ((process-environment (default-value 'process-environment)))
           (herdr-process-environment))))
    (call-process-shell-command command nil 0)
    (let ((deadline (+ (float-time) herdr-server-start-timeout)))
      (while (and (< (float-time) deadline) (not (herdr-available-p)))
        (sleep-for 0.1))
      (herdr-available-p))))

(defun herdr-start-server-if-needed ()
  "Return non-nil once a herdr server answers on our socket.
A server that already answers is left alone.  Otherwise one is started
detached, unless `herdr-auto-start-server' is nil, and this waits up to
`herdr-server-start-timeout' seconds for it to come up.  Signals
`herdr-error' when no server can be reached."
  (or (herdr-available-p)
      (and herdr-auto-start-server (herdr-start-server))
      (signal 'herdr-error
              (list (format "no herdr server answering on %s" (herdr-socket-file))))))

(defun herdr--record-set (record fields)
  "Return RECORD with each of FIELDS, an alist, set to its value."
  (let ((record (copy-alist record)))
    (pcase-dolist (`(,key . ,value) fields)
      (setf (alist-get key record) value))
    record))

(defun herdr--apply-event (record type data)
  "Return terminal RECORD after the event of TYPE carrying DATA.
RECORD is nil for a terminal not seen before; the result is nil when
the event leaves nothing to show for it."
  (pcase type
    ((or "created" "restarted") data)
    ("labels" (or (alist-get 'record data)
                  (and record (herdr--record-set
                               record `((labels . ,(alist-get 'labels data)))))))
    ("removed" record)
    (_ (when record
         (herdr--record-set
          record
          (pcase type
            ("lost" `(,@data (pid) (foreground)))
            ("finished" `(,@data (state . "finished") (foreground)))
            ("turn" `((turn . ,(alist-get 'turn data))))
            ("foreground" `((foreground . ,data)))
            (_ data)))))))

(defun herdr-subscribe (callback &optional closed filter)
  "Follow herdr-core's terminal events and call CALLBACK for each.
CALLBACK receives the event type, the terminal record after the event
and the event's data.  The snapshot the subscription starts from, and
any snapshot replacing it after the stream fell behind, arrive as type
\"snapshot\" for each terminal; a terminal such a replacement no longer
has arrives as \"removed\".  A \"removed\" event passes the last record
the terminal had.  FILTER is an alist of `events.subscribe' params:
`terminal', `children_of', `labels' or `docs'.  CLOSED, when given, is
called with no arguments once the server ends the subscription.
Returns the subscription process; `delete-process' on it unsubscribes
without calling CLOSED."
  (let ((proc (herdr--connect))
        (pending "")
        (records (make-hash-table :test #'equal))
        (seq -1))
    (cl-flet ((take-snapshot (snapshot)
                (let ((previous records))
                  (setq records (make-hash-table :test #'equal)
                        seq (or (alist-get 'seq snapshot) seq))
                  (dolist (record (alist-get 'terminals snapshot))
                    (let ((address (alist-get 'address record)))
                      (remhash address previous)
                      (puthash address record records)
                      (funcall callback "snapshot" record nil)))
                  (maphash (lambda (_address record)
                             (funcall callback "removed" record nil))
                           previous)))
              (take-event (event)
                (let* ((type (alist-get 'type event))
                       (address (alist-get 'terminal event))
                       (data (alist-get 'data event))
                       (record (herdr--apply-event (gethash address records) type data)))
                  (when (and address record (> (or (alist-get 'seq event) (1+ seq)) seq))
                    (setq seq (or (alist-get 'seq event) seq))
                    (if (equal type "removed")
                        (remhash address records)
                      (puthash address record records))
                    (funcall callback type record data)))))
      (set-process-filter
       proc
       (lambda (_proc chunk)
         (setq pending (concat pending chunk))
         (while (string-match "\n" pending)
           (let ((line (substring pending 0 (match-beginning 0))))
             (setq pending (substring pending (match-end 0)))
             (when-let* (((not (string-empty-p line)))
                         (message (ignore-errors (herdr--decode line))))
               (pcase (alist-get 'method message)
                 ("event" (take-event (alist-get 'params message)))
                 ("missed" (take-snapshot (alist-get 'params message)))
                 ('nil (when-let* ((snapshot (alist-get 'result message)))
                         (take-snapshot snapshot))))))))))
    (set-process-sentinel
     proc
     (lambda (proc event)
       (unless (process-live-p proc)
         (let ((buffer (process-buffer proc)))
           (when (buffer-live-p buffer) (kill-buffer buffer)))
         (when (and closed (not (string-prefix-p "deleted" event)))
           (funcall closed)))))
    (process-send-string proc (herdr--payload "events.subscribe" filter))
    proc))

(provide 'herdr-core)
;;; herdr-core.el ends here
