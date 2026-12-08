;;; herdr-input.el --- Type into any herdr-core terminal -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Sören Nikolaus

;; Author: Sören Nikolaus <soeren@code17.io>
;; Version: 0.1.0
;; Keywords: terminals, tools, processes
;; URL: https://github.com/srnnkls/herdr.el

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Input for a terminal whether or not Emacs shows it: a short-lived
;; framed attach to herdr-core at the terminal's own size writes the
;; bytes as a viewer would, without the Enter `terminal.send' adds.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'herdr-core)

(defconst herdr-input--data 0 "Frame kind of stream bytes or a JSON-RPC message.")
(defconst herdr-input--credit 1 "Frame kind returning consumed bytes as credit.")
(defconst herdr-input--close 2 "Frame kind ending a channel.")

(defconst herdr-input--header-size 9
  "Bytes in a frame header: channel u32, kind u8 and length u32.")

(defconst herdr-input--chunk-size (* 1024 1024)
  "Most stream bytes sent in one DATA frame.")

(defun herdr-input--u32 (n)
  "Return N as four little-endian bytes."
  (unibyte-string (logand n 255) (logand (ash n -8) 255)
                  (logand (ash n -16) 255) (logand (ash n -24) 255)))

(defun herdr-input--read-u32 (bytes offset)
  "Return the little-endian u32 in BYTES at OFFSET."
  (logior (aref bytes offset)
          (ash (aref bytes (+ offset 1)) 8)
          (ash (aref bytes (+ offset 2)) 16)
          (ash (aref bytes (+ offset 3)) 24)))

(defun herdr-input-frame (channel kind payload)
  "Return the frame carrying unibyte PAYLOAD of KIND on CHANNEL."
  (concat (herdr-input--u32 channel) (unibyte-string kind)
          (herdr-input--u32 (length payload)) payload))

(defun herdr-input-parse-frames (bytes)
  "Return the complete frames at the start of unibyte BYTES and the rest.
The value is (FRAMES . REST), each frame a list (CHANNEL KIND PAYLOAD)."
  (let ((offset 0)
        frames)
    (while (and (<= (+ offset herdr-input--header-size) (length bytes))
                (let ((end (+ offset herdr-input--header-size
                              (herdr-input--read-u32 bytes (+ offset 5)))))
                  (when (<= end (length bytes))
                    (push (list (herdr-input--read-u32 bytes offset)
                                (aref bytes (+ offset 4))
                                (substring bytes (+ offset herdr-input--header-size) end))
                          frames)
                    (setq offset end)))))
    (cons (nreverse frames) (substring bytes offset))))

(defun herdr-input--paint-end (paint)
  "Return where PAINT's screen modes end, or nil while it is incomplete.
herdr-core closes a first paint's screen with the win32-input-mode
state it never passes through from the program's own output."
  (when (string-match "\e\\[\\?9001[hl]" paint)
    (match-beginning 0)))

(defun herdr-input-bracketed-p (paint)
  "Return non-nil when the screen PAINT replays has bracketed paste on."
  (let ((start 0)
        on)
    (while (string-match "\e\\[\\?\\([0-9;]*\\)\\([hl]\\)" paint start)
      (let ((params (match-string 1 paint))
            (set (equal (match-string 2 paint) "h")))
        (setq start (match-end 0))
        (when (member "2004" (split-string params ";"))
          (setq on set))))
    on))

(defun herdr-input-paste-bytes (text paint)
  "Return TEXT as the bytes a paste sends to the screen PAINT replays.
They are bracketed when the program turned on bracketed paste."
  (let ((bytes (encode-coding-string text 'utf-8 t)))
    (if (herdr-input-bracketed-p paint)
        (concat "\e[200~" bytes "\e[201~")
      bytes)))

(cl-defstruct (herdr-input--link (:constructor herdr-input--make-link))
  "A framed connection being read up to DEADLINE."
  process deadline)

(defun herdr-input--wait (link)
  "Wait for more output on LINK, or signal when it timed out or closed."
  (let ((process (herdr-input--link-process link)))
    (cond
     ((> (float-time) (herdr-input--link-deadline link))
      (signal 'herdr-error (list "Timed out writing to the herdr terminal")))
     ((not (process-live-p process))
      (signal 'herdr-error (list "Connection closed by herdr")))
     (t (accept-process-output process 0.05 nil 1)))))

(defun herdr-input--take (link take)
  "Call TAKE on LINK's unread bytes until it returns non-nil.
TAKE returns nil while it needs more, else (VALUE . CONSUMED), and the
first CONSUMED bytes are then dropped; return VALUE."
  (let (taken)
    (while (not (setq taken (with-current-buffer
                                (process-buffer (herdr-input--link-process link))
                              (when-let* ((got (funcall take (buffer-string))))
                                (delete-region (point-min) (+ (point-min) (cdr got)))
                                got))))
      (herdr-input--wait link))
    (car taken)))

(defun herdr-input--next-frame (link)
  "Return the next frame LINK reads."
  (herdr-input--take
   link
   (lambda (bytes)
     (when-let* ((frame (car (car (herdr-input-parse-frames bytes)))))
       (cons frame (+ herdr-input--header-size (length (nth 2 frame))))))))

(defun herdr-input--send (link channel kind payload)
  "Send PAYLOAD of KIND on CHANNEL over LINK."
  (process-send-string (herdr-input--link-process link)
                       (herdr-input-frame channel kind payload)))

(defun herdr-input--result (response)
  "Return the result of the JSON-RPC RESPONSE or signal its error."
  (when-let* ((err (alist-get 'error response)))
    (signal 'herdr-api-error
            (list (herdr--error-code err) (alist-get 'message err))))
  (alist-get 'result response))

(defun herdr-input--hello (link)
  "Switch LINK to framed mode."
  (process-send-string (herdr-input--link-process link)
                       (herdr--payload "hello" '((framed . t))))
  (herdr-input--result
   (herdr--decode
    (decode-coding-string
     (herdr-input--take
      link
      (lambda (bytes)
        (when-let* ((end (string-search "\n" bytes)))
          (cons (substring bytes 0 end) (1+ end)))))
     'utf-8))))

(defun herdr-input--attach (link terminal)
  "Attach LINK to TERMINAL at its size and return the stream's first paint.
The value is (CHANNEL . PAINT)."
  (let* ((size (herdr-request "terminal.get" `((terminal . ,terminal))))
         (id (format "emacs:%d" (cl-incf herdr--request-counter)))
         channel
         (paint ""))
    (herdr-input--send
     link 0 herdr-input--data
     (json-serialize `((id . ,id)
                       (method . "terminal.attach")
                       (params . ((terminal . ,terminal)
                                  (cols . ,(alist-get 'cols size))
                                  (rows . ,(alist-get 'rows size))
                                  (history . 0))))))
    (while (not (and channel (herdr-input--paint-end paint)))
      (pcase-let ((`(,from ,kind ,payload) (herdr-input--next-frame link)))
        (cond
         ((and (= from 0) (= kind herdr-input--data))
          (let ((response (herdr--decode (decode-coding-string payload 'utf-8))))
            (when (equal (alist-get 'id response) id)
              (setq channel (alist-get 'channel (herdr-input--result response))))))
         ((and (eql from channel) (= kind herdr-input--data))
          (setq paint (concat paint payload))
          (herdr-input--send link from herdr-input--credit
                             (herdr-input--u32 (length payload))))
         ((and (eql from channel) (= kind herdr-input--close))
          (signal 'herdr-error
                  (list (format "%s closed: %s" terminal
                                (decode-coding-string payload 'utf-8))))))))
    (cons channel (substring paint 0 (herdr-input--paint-end paint)))))

(defun herdr-input--detach (link channel)
  "Close CHANNEL over LINK and wait for herdr-core to confirm it."
  (herdr-input--send link channel herdr-input--close "")
  (while (pcase (herdr-input--next-frame link)
           (`(,from ,kind . ,_) (not (and (= from channel)
                                          (= kind herdr-input--close)))))))

(defun herdr-input-write (terminal bytes-function)
  "Write to TERMINAL the bytes BYTES-FUNCTION returns for its first paint.
BYTES-FUNCTION takes the unibyte paint and returns unibyte bytes.  Return
non-nil once herdr-core has taken them; signal `herdr-error' when it
cannot be reached or does not answer within `herdr-request-timeout'."
  (let* ((process (herdr--connect))
         (link (herdr-input--make-link
                :process process
                :deadline (+ (float-time) herdr-request-timeout))))
    (unwind-protect
        (progn
          (set-process-coding-system process 'binary 'binary)
          (with-current-buffer (process-buffer process)
            (set-buffer-multibyte nil))
          (herdr-input--hello link)
          (pcase-let* ((`(,channel . ,paint) (herdr-input--attach link terminal))
                       (bytes (funcall bytes-function paint)))
            (cl-loop for start from 0 below (length bytes) by herdr-input--chunk-size
                     do (herdr-input--send
                         link channel herdr-input--data
                         (substring bytes start
                                    (min (length bytes)
                                         (+ start herdr-input--chunk-size)))))
            (herdr-input--detach link channel))
          t)
      (herdr--close process))))

(defun herdr-input-send (terminal text)
  "Type TEXT into TERMINAL as raw input."
  (let ((bytes (encode-coding-string text 'utf-8 t)))
    (herdr-input-write terminal (lambda (_paint) bytes))))

(defun herdr-input-paste (terminal text)
  "Paste TEXT into TERMINAL, without submitting it."
  (herdr-input-write terminal (apply-partially #'herdr-input-paste-bytes text)))

(provide 'herdr-input)
;;; herdr-input.el ends here
