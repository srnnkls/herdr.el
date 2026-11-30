;; -*- mode: eask; lexical-binding: t -*-

(package "herdr"
         "0.1.0"
         "Control persistent herdr terminal workspaces")

(website-url "https://github.com/srnnkls/herdr.el")
(license "GPL-3.0-or-later")

(keywords "terminals" "tools" "processes")

(package-file "herdr.el")

(source 'gnu)
(source 'nongnu)
(source 'melpa)

(depends-on "emacs" "29.1")
(depends-on "transient" "0.13.0")
(depends-on "magit-section" "4.0.0")

(development
 (depends-on "eat")
 (depends-on "flycheck")
 (depends-on "projectile"))

(load-paths ".")

(files "herdr*.el"
       "bin/herdr-herd"
       "bin/herdr-raw"
       "bin/herdr-yield"
       "LICENSE"
       '(:exclude "herdr*-tests.el"))

(defconst herdr-test-file-spec
  '("herdr*-tests.el")
  "File spec for ERT suites excluded from the package files.")

(load (expand-file-name ".loqui/elisp/strict.el"
                        (file-name-directory load-file-name))
      nil t)

(script "test" (loqui-eask-command "eask test ert" herdr-test-file-spec))

(script "compile-tests"
        (loqui-eask-command "eask compile --clean --strict" herdr-test-file-spec))
