;;; herdr-herd.el --- Sets of agents aware of each other -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; A herd is a named set of agents that know each other's terminals and
;; know the `hc' CLI is how they reach one another.  Joining one sends
;; the member a roster; nothing is written into the project it works in,
;; so a harness without a skill mechanism joins on the same terms as
;; Claude.
;;
;; Membership lives in herdr-core, not in Emacs: a member's terminal
;; carries the label `herd' naming its herd.  Neither the agent's name
;; nor any other label is touched, and peers reach each other by
;; terminal id.  An agent joins or reads a herd with `hc label' and
;; `hc ls', and needs no editor running.  The label lasts as long as the
;; terminal.
;;
;; A member started from a herd may be made a child of a lead member,
;; so that herdr-core types a note into the lead when the member
;; finishes a turn, gets stuck, or exits.  That happens only when asked
;; for, with `herdr-herd-start' under a prefix argument or the menu's
;; `--child' switch.

;;; Code:

(require 'cl-lib)
(require 'eieio)
(require 'magit-section)
(require 'seq)
(require 'subr-x)
(require 'transient)
(require 'herdr-agent)

(declare-function herdr-status-refresh "herdr-status" ())
(declare-function herdr-status-entry-at-point "herdr-status" ())

(defgroup herdr-herd nil
  "Sets of herdr agents made aware of each other."
  :group 'herdr)

(defcustom herdr-herd-notice-prefix "[herd "
  "What opens a one-line notice sent to a herd's members.
The herd's name and a closing bracket follow it, so an agent, or a hook
reading the prompt an agent received, can tell a notice from a task."
  :type 'string
  :group 'herdr-herd)

(defcustom herdr-herd-busy-states '("working" "blocked")
  "Agent states a herd will not prompt into.
A prompt sent to an agent in one of these interleaves with the turn it
is in the middle of."
  :type '(repeat string)
  :group 'herdr-herd)

(defcustom herdr-herd-command
  (lambda ()
    (when-let* ((library (locate-library "herdr-herd")))
      (let ((script (expand-file-name
                     "bin/herdr-herd" (file-name-directory library))))
        (and (file-executable-p script) script))))
  "How a joining agent is told to reach the `herdr-herd' helper.
A function of no arguments returning its path, a path, or nil to tell
agents only the plain `herdr' commands the helper wraps."
  :type '(choice (const :tag "Do not mention it" nil) function file)
  :group 'herdr-herd)

(defcustom herdr-herd-protocol "\
You are in a herd: terminals labelled herd=<herd>, reached by terminal id.
  hc send <terminal> \"<msg>\"   # interrupts; `hc get <terminal>' first
  hc read <terminal>
  hc ls --label herd=<herd>
Join or leave: hc label $HC_TERMINAL_ID herd=<herd> | herd=
Lines opening `[herd' are notices: do not reply. Keep messages short."
  "What a joining agent is told about being in a herd.
The live roster is appended to this when a member joins."
  :type 'string
  :group 'herdr-herd)

(defvar herdr-herd-protocol-functions nil
  "Functions returning further paragraphs of the herd protocol, or nil.
Each is called with the herd and runs after `herdr-herd-protocol' in
what a joining member is told.")

(defvar herdr-herd-sent-functions nil
  "Functions called with the entry and text of every prompt a herd command sends.")

;;;; Membership

(defun herdr-herd--valid-name-p (name)
  "Return non-nil when NAME can name a herd or a member of one."
  (and (stringp name)
       (string-match-p "\\`[^[:space:]]+\\'" name)))

(defun herdr-herd--put (entry herd)
  "Label ENTRY's terminal as in HERD, taking it out of its herd when HERD is nil."
  (herdr-api-terminal-label `((herd . ,(or herd ""))) (alist-get 'terminal_id entry)))

(defun herdr-herd--with-membership (entry herd)
  "Return ENTRY as herdr-core reports it once it is in HERD."
  (cons (cons 'tokens (cons (cons 'herd herd)
                            (assq-delete-all
                             'herd (copy-alist (alist-get 'tokens entry)))))
        entry))

(defun herdr-herd--target (entry)
  "Return the target `herdr-agent-prompt' reaches ENTRY's terminal by."
  (cons (herdr--entry-server entry) (alist-get 'terminal_id entry)))

(defun herdr-herd--same-terminal-p (one other)
  "Return non-nil when entries ONE and OTHER name the same terminal."
  (equal (alist-get 'terminal_id one) (alist-get 'terminal_id other)))

;;;; Reading the herds

(defun herdr-herd-live-agents ()
  "Return the live agent entries a command reads a member from."
  (seq-filter (lambda (entry) (alist-get 'terminal_id entry))
              (herdr-entries-in-scope)))

(defun herdr-herd-terminals ()
  "Return every live herdr-core terminal as an entry, agent or not."
  (mapcar #'herdr--terminal-entry
          (alist-get 'terminals (herdr-api-terminal-list))))

(defun herdr-herd-label (herd)
  "Return HERD as the dashboard shows it."
  herd)

(defun herdr-herd-of-entry (entry)
  "Return the name of the herd ENTRY's terminal belongs to, or nil."
  (let ((name (alist-get 'herd (alist-get 'tokens entry))))
    (and (stringp name) (not (string-empty-p name)) name)))

(defun herdr-herds (&optional agents)
  "Return every herd as an alist of its name to the entries in it.
AGENTS are the entries to read, every live terminal by default.  Herds
come out in name order, members in the order herdr-core reports them."
  (let (herds)
    (dolist (entry (or agents (herdr-herd-terminals)))
      (when-let* ((herd (herdr-herd-of-entry entry)))
        (push entry (alist-get herd herds nil nil #'equal))))
    (sort (mapcar (lambda (herd) (cons (car herd) (reverse (cdr herd)))) herds)
          (lambda (a b) (string< (car a) (car b))))))

(defun herdr-herd-names ()
  "Return the name of every herd with a live member."
  (mapcar #'car (herdr-herds)))

(defun herdr-herd-member-entries (herd &optional agents)
  "Return the live entries of HERD.
AGENTS are the entries to read, every live terminal by default."
  (cdr (assoc herd (herdr-herds agents))))

(defun herdr-herd-entry-brief (entry)
  "Return ENTRY as its name, harness and terminal, for a one-line notice."
  (format "%s (%s, %s)"
          (herdr--entry-label entry)
          (or (alist-get 'agent entry) "?")
          (alist-get 'terminal_id entry)))

(defun herdr-herd--roster-line (entry)
  "Return ENTRY as one line of a roster: its terminal, name and harness."
  (format "  %-8s %s (%s)"
          (or (alist-get 'terminal_id entry) "?")
          (herdr--entry-label entry)
          (or (alist-get 'agent entry) "?")))

(defun herdr-herd--helper ()
  "Return what to tell a joining agent about the `herdr-herd' helper, or nil."
  (when-let* ((script (if (functionp herdr-herd-command)
                          (funcall herdr-herd-command)
                        herdr-herd-command)))
    (concat "Helper: " script
            " list|peers|of|join <herd>|leave|say <msg>|tell <terminal> <msg>")))

(defun herdr-herd--roster (herd self members)
  "Return the prompt telling SELF, an entry, it is in HERD alongside MEMBERS."
  (let ((peers (seq-remove (lambda (entry) (herdr-herd--same-terminal-p entry self))
                           members)))
    (concat "/herd " herd " — you are " (herdr--entry-label self)
            " in terminal " (alist-get 'terminal_id self) "\n"
            herdr-herd-protocol "\n"
            (mapconcat (lambda (paragraph) (concat paragraph "\n"))
                       (delq nil (mapcar (lambda (function) (funcall function herd))
                                         herdr-herd-protocol-functions))
                       "")
            (when-let* ((helper (herdr-herd--helper)))
              (concat helper "\n"))
            (if peers
                (concat "Peers:\n"
                        (string-join (mapcar #'herdr-herd--roster-line peers)
                                     "\n"))
              "No peers yet.")
            "\n")))

(defun herdr-herd-notice (herd text)
  "Return TEXT as a one-line notice to a member of HERD.
It opens with `herdr-herd-notice-prefix' and HERD's name, which the
protocol tells a member not to answer."
  (format "%s%s] %s" herdr-herd-notice-prefix herd text))

(defun herdr-herd--members-with (herd entries)
  "Return HERD's live members with ENTRIES ahead of them.
ENTRIES are members herdr-core may not report as such yet."
  (append entries
          (seq-remove (lambda (member)
                        (seq-some (lambda (entry)
                                    (herdr-herd--same-terminal-p member entry))
                                  entries))
                      (herdr-herd-member-entries herd))))

(defun herdr-herd--busy-p (entry)
  "Return non-nil when ENTRY's agent should not be prompted right now."
  (member (alist-get 'agent_status entry) herdr-herd-busy-states))

(defun herdr-herd--report (herd sent skipped verb)
  "Say that VERB reached SENT members of HERD when it SKIPPED some."
  (when skipped
    (message "herd %s: %s %d, skipped %s" herd verb sent
             (string-join (mapcar (lambda (skip)
                                    (format "%s (%s)" (car skip) (cdr skip)))
                                  skipped)
                          ", ")))
  skipped)

(defun herdr-herd--send (herd members text-function verb)
  "Send every idle member of HERD what TEXT-FUNCTION makes of it.
MEMBERS are the entries to reach.  VERB heads the report."
  (let ((sent 0)
        (skipped nil))
    (dolist (entry members)
      (if (herdr-herd--busy-p entry)
          (push (cons (herdr--entry-label entry)
                      (alist-get 'agent_status entry))
                skipped)
        (let ((text (funcall text-function entry)))
          (herdr-agent-prompt (herdr-herd--target entry) text)
          (run-hook-with-args 'herdr-herd-sent-functions entry text))
        (setq sent (1+ sent))))
    (herdr-herd--report herd sent (nreverse skipped) verb)))

(defun herdr-herd--announce (herd)
  "Send every live member of HERD the current roster."
  (let ((members (herdr-herd-member-entries herd)))
    (herdr-herd--send
     herd members
     (lambda (entry)
       (herdr-herd--roster herd entry members))
     "told")))

(defun herdr-herd--welcome (herd joined)
  "Tell JOINED the roster of HERD and the other members who joined."
  (let* ((members (herdr-herd--members-with herd joined))
         (others (seq-remove (lambda (member)
                               (seq-some (lambda (entry)
                                           (herdr-herd--same-terminal-p member entry))
                                         joined))
                             members)))
    (herdr-herd--send herd joined
                      (lambda (entry)
                        (herdr-herd--roster herd entry members))
                      "welcomed")
    (when others
      (herdr-herd--send
       herd others
       (lambda (_entry)
         (herdr-herd-notice
          herd (string-join
                (mapcar (lambda (entry)
                          (format "%s joined." (herdr-herd-entry-brief entry)))
                        joined)
                " ")))
       "told"))))

;;;; Reading the dashboard

(defun herdr-herd--section-value (type)
  "Return the value of the section at point of TYPE, walking up to it."
  (let ((section (magit-current-section))
        (found nil))
    (while (and section (not found))
      (when (eq (oref section type) type)
        (setq found (oref section value)))
      (setq section (oref section parent)))
    found))

(defun herdr-herd-at-point ()
  "Return the name of the herd the section at point belongs to, or nil."
  (or (herdr-herd--section-value 'herdr-status-herd)
      (when-let* ((entry (herdr-herd--section-value 'herdr-status-agent)))
        (herdr-herd-of-entry entry))))

(defun herdr-herd--read (prompt &optional require)
  "Read the name of a herd with PROMPT, offering the herd at point.
REQUIRE non-nil refuses a name no live terminal carries."
  (let ((names (herdr-herd-names))
        (default (herdr-herd-at-point)))
    (when (and require (null names))
      (user-error "No herd has a live member"))
    (completing-read (format-prompt prompt default)
                     names nil require nil nil default)))

(defun herdr-herd--read-entries (&optional prompt)
  "Return the agent entries to act on, from the region or by completion.
Completion asks with PROMPT."
  (or (herdr-herd--region-entries)
      (let* ((candidates (mapcar (lambda (entry)
                                   (cons (herdr--entry-label entry) entry))
                                 (herdr-herd-live-agents)))
             (chosen (progn
                       (unless candidates
                         (user-error "No agent is running"))
                       (completing-read-multiple
                        (or prompt "Agents: ")
                        (mapcar #'car candidates) nil t))))
        (delq nil (mapcar (lambda (label) (cdr (assoc label candidates)))
                          chosen)))))

(defun herdr-herd--region-entries ()
  "Return the agent entries of the rows the region covers."
  (when (and (use-region-p) (derived-mode-p 'herdr-status-mode))
    (let ((end (region-end))
          (entries nil))
      (save-excursion
        (goto-char (region-beginning))
        (while (< (point) end)
          (when-let* ((entry (herdr-status-entry-at-point))
                      ((alist-get 'terminal_id entry))
                      ((not (member entry entries))))
            (push entry entries))
          (forward-line 1)))
      (nreverse entries))))

(defun herdr-herd--read-lead (herd)
  "Read the member of HERD a new member is started as a child of.
The agent at point is offered where it is a member."
  (let* ((members (or (herdr-herd-member-entries herd)
                      (user-error "Herd %s has no member to lead" herd)))
         (candidates (mapcar (lambda (entry)
                               (cons (format "%s (%s)" (herdr--entry-label entry)
                                             (alist-get 'terminal_id entry))
                                     entry))
                             members))
         (at-point (herdr-herd--section-value 'herdr-status-agent))
         (default (car (seq-find (lambda (candidate)
                                   (and at-point
                                        (herdr-herd--same-terminal-p
                                         (cdr candidate) at-point)))
                                 candidates))))
    (cdr (assoc (completing-read (format-prompt "Lead of herd %s" default herd)
                                 candidates nil t nil nil default)
                candidates))))

(defun herdr-herd--refresh ()
  "Redraw the dashboard when point is in one."
  (when (derived-mode-p 'herdr-status-mode)
    (herdr-status-refresh)))

;;;; Children of a lead

(defun herdr-herd--as-child-p ()
  "Return non-nil when the command running was asked to start a child."
  (or current-prefix-arg
      (and (eq transient-current-command 'herdr-herd-dispatch)
           (member "--child" (transient-args 'herdr-herd-dispatch)))))

(defun herdr-herd--call-as-child (lead function)
  "Call FUNCTION with the terminals it runs made children of LEAD.
LEAD is a terminal id.  herdr-core types a note into LEAD when a child
finishes a turn, gets stuck, or exits; the child outlives LEAD."
  (let ((run (symbol-function 'herdr-api-terminal-run)))
    (cl-letf (((symbol-function 'herdr-api-terminal-run)
               (lambda (&rest keys)
                 (apply run :parent lead :outlive-parent t
                        (cl-loop for (key value) on keys by #'cddr
                                 unless (memq key '(:parent :no-parent :outlive-parent))
                                 nconc (list key value))))))
      (funcall function))))

;;;; Commands

;;;###autoload
(defun herdr-herd-add (entries herd)
  "Put ENTRIES in the herd named HERD and tell every member who is in it now."
  (interactive
   (let* ((herd (herdr-herd--read "Add to herd"))
          (at-point (herdr-herd--section-value 'herdr-status-agent)))
     (list (if at-point
               (list at-point)
             (herdr-herd--read-entries))
           herd)))
  (unless (herdr-herd--valid-name-p herd)
    (user-error "A herd name carries no whitespace: %s" herd))
  (let ((joined nil))
    (dolist (entry entries)
      (cond
       ((null (alist-get 'terminal_id entry))
        (message "herd %s: herdr-core reports no terminal for %s, skipped"
                 herd (herdr--entry-label entry)))
       ((equal (herdr-herd-of-entry entry) herd)
        (message "herd %s: %s is already a member"
                 herd (herdr--entry-label entry)))
       (t (herdr-herd--put entry herd)
          (push (herdr-herd--with-membership entry herd) joined))))
    (herdr-herd--refresh)
    (when joined
      (herdr-herd--welcome herd (nreverse joined)))))

;;;###autoload
(defun herdr-herd-enlist (session herd)
  "Put the agent SESSION is starting in HERD, and welcome it once it is ready.
SESSION is an agent session started without waiting, whose terminal
herdr-core already reports.  Its label goes on now, so the dashboard
draws it in HERD from the start; the roster waits for the agent to take
a prompt."
  (let ((terminal (herdr-agent-session-terminal session)))
    (herdr-herd--put `((terminal_id . ,terminal)) herd)
    (herdr-agent-when-ready
     session
     (lambda (_session)
       (when-let* ((joined (seq-find
                            (lambda (member)
                              (equal (alist-get 'terminal_id member) terminal))
                            (herdr-herd-member-entries herd))))
         (herdr-herd--welcome herd (list joined)))))))

;;;###autoload
(defun herdr-herd-start (herd kind &optional lead)
  "Start a KIND agent in the herd named HERD.
It works where the agent at point does, else in `default-directory'.
LEAD non-nil, a member's entry, starts it as a child of LEAD's terminal,
so herdr-core tells LEAD when it finishes a turn, gets stuck, or exits.
Interactively a prefix argument, or the menu's `--child' switch, reads
LEAD among HERD's members.  Return the started agent session."
  (interactive
   (let* ((herd (herdr-herd--read "Start in herd"))
          (harnesses (mapcar #'car herdr-agent-harnesses))
          (kind (completing-read (format-prompt "Harness" (car harnesses))
                                 harnesses nil t nil nil (car harnesses))))
     (list herd kind (and (herdr-herd--as-child-p) (herdr-herd--read-lead herd)))))
  (unless (herdr-herd--valid-name-p herd)
    (user-error "A herd name carries no whitespace: %s" herd))
  (let* ((at-point (herdr-herd--section-value 'herdr-status-agent))
         (root (or (and at-point (herdr-entry-directory at-point))
                   default-directory))
         (start (lambda ()
                  (herdr-agent-start kind nil :project-root root :wait nil)))
         (started (if lead
                      (herdr-herd--call-as-child (alist-get 'terminal_id lead) start)
                    (funcall start))))
    (herdr-herd-enlist started herd)
    (herdr-herd--refresh)
    started))

;;;###autoload
(defun herdr-herd-add-many (entries herd)
  "Put several ENTRIES in the herd named HERD at once.
The rows the region covers are taken where there is one, and the live
agents are offered for completion where there is not."
  (interactive
   (let ((herd (herdr-herd--read "Add to herd")))
     (list (herdr-herd--read-entries) herd)))
  (herdr-herd-add entries herd))

;;;###autoload
(defun herdr-herd-remove (entry)
  "Take ENTRY's agent out of the herd it is in."
  (interactive (list (or (herdr-herd--section-value 'herdr-status-agent)
                         (user-error "No agent at point"))))
  (let ((herd (or (herdr-herd-of-entry entry)
                  (user-error "%s is in no herd" (herdr--entry-label entry)))))
    (herdr-herd--put entry nil)
    (herdr-herd--refresh)
    (when-let* ((members (seq-remove (lambda (member)
                                       (herdr-herd--same-terminal-p member entry))
                                     (herdr-herd-member-entries herd))))
      (herdr-herd--send herd members
                        (lambda (_member)
                          (herdr-herd-notice
                           herd (format "%s left." (herdr--entry-label entry))))
                        "told"))))

;;;###autoload
(defun herdr-herd-dissolve (herd)
  "Take every member out of the herd named HERD, leaving the agents running."
  (interactive (list (herdr-herd--read "Dissolve herd" t)))
  (let ((members (herdr-herd-member-entries herd)))
    (when (yes-or-no-p (format "Dissolve herd %s (%d member%s)? "
                               herd (length members)
                               (if (= 1 (length members)) "" "s")))
      (dolist (entry members)
        (herdr-herd--put entry nil))
      (herdr-herd--refresh))))

;;;###autoload
(defun herdr-herd-announce (herd)
  "Send every live member of the herd named HERD the current roster."
  (interactive (list (herdr-herd--read "Announce herd" t)))
  (herdr-herd--announce herd))

;;;###autoload
(defun herdr-herd-broadcast (herd text)
  "Send TEXT to every live member of the herd named HERD."
  (interactive
   (let ((herd (herdr-herd--read "Broadcast to herd" t)))
     (list herd (read-string (format "Prompt herd %s: " herd)))))
  (herdr-herd--send herd (herdr-herd-member-entries herd)
                    (lambda (_entry) text) "sent to")
  (herdr-herd--refresh))

(defun herdr-herd--dispatch-description ()
  "Return how many herds there are, for the menu heading."
  (let ((herds (herdr-herds)))
    (if herds
        (format "herds  ·  %d" (length herds))
      "herds  ·  none yet")))

;;;###autoload
(transient-define-prefix herdr-herd-dispatch ()
  "Manage the herds agents belong to."
  [:description herdr-herd--dispatch-description
                ["Membership"
                 ("a" "add agent at point" herdr-herd-add)
                 ("A" "add several" herdr-herd-add-many)
                 ("n" "start a new member" herdr-herd-start)
                 ("-c" "as a child of a lead" "--child")
                 ("r" "remove agent at point" herdr-herd-remove)
                 ("d" "dissolve" herdr-herd-dissolve)]
                ["Tell"
                 ("b" "broadcast" herdr-herd-broadcast)
                 ("R" "re-announce roster" herdr-herd-announce)]])

(provide 'herdr-herd)
;;; herdr-herd.el ends here
