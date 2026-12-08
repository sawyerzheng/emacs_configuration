;;; test-claude-code-ide-tramp.el --- Tests for the claude TRAMP bridge -*- lexical-binding: t; -*-

;;; Commentary:
;; Run with:
;;   emacs -Q --batch -L ~/.conf.d \
;;     -L <claude-code-ide-build> -L <websocket-build> \
;;     -L <transient-build> -L <cond-let-build> \
;;     -l ~/.conf.d/tests/test-claude-code-ide-tramp.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'init-claude-code-ide-tramp)

(ert-deftest my-claude-tramp-translate-value ()
  (let* ((prefix "/ssh:example:")
         (value (list (cons 'filePath "/ssh:example:/tmp/a.py")
                      (cons 'items (vector "/ssh:example:/tmp/b.py"
                                           "/local/c.py"))))
         (translated
          (my/claude-code-ide-tramp--translate-value value prefix)))
    (should (equal (alist-get 'filePath translated) "/tmp/a.py"))
    (should (equal (aref (alist-get 'items translated) 0) "/tmp/b.py"))
    (should (equal (aref (alist-get 'items translated) 1) "/local/c.py"))))

(ert-deftest my-claude-tramp-replace-localhost ()
  (let ((value '((mcpServers
                  (emacs-tools
                   (type . "http")
                   (url . "http://localhost:1234/mcp/session"))))))
    (should (equal
             (my/claude-code-ide-tramp--replace-localhost value)
             '((mcpServers
                (emacs-tools
                 (type . "http")
                 (url . "http://127.0.0.1:1234/mcp/session"))))))))

(ert-deftest my-claude-tramp-remote-lockfile-content ()
  (let* ((json-text
          (json-serialize
           '((pid . 42)
             (workspaceFolders . ["/ssh:example:/tmp/"])
             (ideName . "Emacs")
             (transport . "ws")
             (authToken . "secret"))))
         (content
          (my/claude-code-ide-tramp--remote-lockfile-content
           json-text "/ssh:example:/tmp/")))
    (should-not (string-match-p "\"pid\"" content))
    (should (string-match-p "\"workspaceFolders\":\\[\"/tmp/\"\\]" content))
    (should (string-match-p "\"authToken\":\"secret\"" content))))

(ert-deftest my-claude-tramp-remote-path-p ()
  (should (my/claude-code-ide-tramp--remote-path-p "/ssh:example:/tmp/"))
  (should-not (my/claude-code-ide-tramp--remote-path-p "/tmp/"))
  (should-not (my/claude-code-ide-tramp--remote-path-p
               "/docker:container:/tmp/")))

(ert-deftest my-claude-tramp-advice-installed ()
  (should (advice-member-p
           #'my/claude-code-ide-tramp--create-terminal-session-advice
           'claude-code-ide--create-terminal-session))
  (should (advice-member-p
           #'my/claude-code-ide-tramp--create-lockfile-advice
           'claude-code-ide-mcp--create-lockfile))
  (should (advice-member-p
           #'my/claude-code-ide-tramp--send-notification-advice
           'claude-code-ide-mcp--send-notification)))

(ert-deftest my-claude-tramp-mirror-failure-restores-local-lockfile ()
  (let ((local-lock (make-temp-file "claude-tramp-lock-")))
    (unwind-protect
        (progn
          (with-temp-file local-lock (insert "original"))
          (cl-letf (((symbol-function 'claude-code-ide-mcp--lockfile-path)
                     (lambda (_port) local-lock))
                    ((symbol-function 'my/claude-code-ide-tramp--mirror-lockfile)
                     (lambda (&rest _) (error "mirror failed"))))
            (should-error
             (my/claude-code-ide-tramp--create-lockfile-advice
              (lambda (port _project-dir)
                (with-temp-file (claude-code-ide-mcp--lockfile-path port)
                  (insert "new")))
              1234 "/ssh:example:/tmp/")
             :type 'error))
          (should (file-exists-p local-lock))
          (should (equal
                   (with-temp-buffer
                     (insert-file-contents local-lock)
                     (buffer-string))
                   "original")))
      (when (file-exists-p local-lock)
        (delete-file local-lock)))))

(ert-deftest my-claude-tramp-mirror-failure-deletes-new-local-lockfile ()
  (let ((local-lock (make-temp-name "/tmp/claude-tramp-lock-")))
    (unwind-protect
        (progn
          (cl-letf (((symbol-function 'claude-code-ide-mcp--lockfile-path)
                     (lambda (_port) local-lock))
                    ((symbol-function 'my/claude-code-ide-tramp--mirror-lockfile)
                     (lambda (&rest _) (error "mirror failed"))))
            (should-error
             (my/claude-code-ide-tramp--create-lockfile-advice
              (lambda (port _project-dir)
                (with-temp-file (claude-code-ide-mcp--lockfile-path port)
                  (insert "new")))
              1234 "/ssh:example:/tmp/")
             :type 'error))
          (should-not (file-exists-p local-lock)))
      (when (file-exists-p local-lock)
        (delete-file local-lock)))))

(provide 'test-claude-code-ide-tramp)
;;; test-claude-code-ide-tramp.el ends here
