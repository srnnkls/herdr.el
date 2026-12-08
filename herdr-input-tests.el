;;; herdr-input-tests.el --- Tests for herdr-input.el -*- lexical-binding: t; -*-

(require 'ert)
(require 'herdr-input)

(ert-deftest herdr-input-frame-encodes-a-little-endian-header ()
  (should (equal (herdr-input-frame 258 1 "ab")
                 (unibyte-string 2 1 0 0 1 2 0 0 0 ?a ?b)))
  (should (equal (herdr-input-frame 0 2 "")
                 (unibyte-string 0 0 0 0 2 0 0 0 0)))
  (should-not (multibyte-string-p (herdr-input-frame 1 0 "x"))))

(ert-deftest herdr-input-parse-frames-round-trips-and-keeps-a-partial-tail ()
  (let* ((payload (encode-coding-string "λ\e[?2004h" 'utf-8))
         (bytes (concat (herdr-input-frame 0 0 "{}")
                        (herdr-input-frame 70000 1 (unibyte-string 0 0 4 0))
                        (herdr-input-frame 3 0 payload))))
    (should (equal (herdr-input-parse-frames bytes)
                   (cons (list (list 0 0 "{}")
                               (list 70000 1 (unibyte-string 0 0 4 0))
                               (list 3 0 payload))
                         "")))
    (dolist (cut '(4 12 20))
      (let ((parsed (herdr-input-parse-frames (substring bytes 0 cut))))
        (should (equal (concat (apply #'concat
                                      (mapcar (lambda (frame)
                                                (apply #'herdr-input-frame frame))
                                              (car parsed)))
                               (cdr parsed))
                       (substring bytes 0 cut)))))
    (should (equal (car (herdr-input-parse-frames (substring bytes 0 12)))
                   (list (list 0 0 "{}"))))))

(ert-deftest herdr-input-paint-end-waits-for-the-win32-input-mode-state ()
  (should-not (herdr-input--paint-end "\e[?2004l\e[Hhello"))
  (should (= (herdr-input--paint-end "\e[?2004lhi\e[?9001l\e]7501;x\a") 10)))

(ert-deftest herdr-input-paste-brackets-only-when-the-screen-asked ()
  (let ((reset "\e[!p\e[?1000l\e[?2004l\e[H\e[2J"))
    (should (equal (herdr-input-paste-bytes "a λ" reset)
                   (encode-coding-string "a λ" 'utf-8)))
    (should (equal (herdr-input-paste-bytes "a" (concat reset "\e[?1;2004hprompt"))
                   "\e[200~a\e[201~"))
    (should (equal (herdr-input-paste-bytes "a" (concat reset "\e[?2004h\e[?2004l"))
                   "a"))
    (should-not (multibyte-string-p (herdr-input-paste-bytes "λ" reset)))))

(provide 'herdr-input-tests)
;;; herdr-input-tests.el ends here
