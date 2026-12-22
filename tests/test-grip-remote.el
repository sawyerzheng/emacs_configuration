;;; test-grip-remote.el --- Tests for init-grip-remote -*- lexical-binding: t; -*-

;;; Commentary:
;; Run with:
;;   emacs -Q --batch -L ~/.conf.d -L <grip-mode-build-dir> \
;;     -l ~/.conf.d/tests/test-grip-remote.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'init-grip-remote)
(require 'init-grip-preview)
(require 'grip-mode)

;; Make the rpc test meaningful when tramp-rpc is on the load path.
(condition-case nil
    (require 'tramp-rpc)
  (error nil))

;;; Parsing helpers

(ert-deftest my-grip-parse-remote-port ()
  (should (= 34903
             (my/grip--parse-remote-port
              "🚀 Starting server: http://127.0.0.1:34903/test.md")))
  (should (= 6419
             (my/grip--parse-remote-port
              "http://127.0.0.1:6419/README.md\nmore output")))
  (should-not (my/grip--parse-remote-port "no port here"))
  (should-not (my/grip--parse-remote-port nil)))

(ert-deftest my-grip-unique-process-name ()
  (let ((name (my/grip--unique-process-name "grip-test")))
    (should (string-prefix-p "grip-test-" name))
    (should-not (get-process name))))

;;; SSH spec

(ert-deftest my-grip-ssh-spec-ssh ()
  (should (equal (my/grip--ssh-spec "/ssh:example:/tmp/")
                 '("example" nil nil))))

(ert-deftest my-grip-ssh-spec-user-port ()
  (should (equal (my/grip--ssh-spec "/ssh:user@example#2022:/tmp/")
                 '("example" "user" "2022"))))

(ert-deftest my-grip-ssh-spec-rpc ()
  (skip-unless (assoc "rpc" tramp-methods))
  (should (equal (my/grip--ssh-spec "/rpc:release66:/tmp/")
                 '("release66" nil nil))))

(ert-deftest my-grip-ssh-spec-rejects-docker ()
  (should-error (my/grip--ssh-spec "/docker:container:/tmp/")
                :type 'user-error))

(ert-deftest my-grip-ssh-spec-rejects-hop ()
  (should-error (my/grip--ssh-spec "/ssh:host1|sudo:root@host2:/tmp/")
                :type 'user-error))

;;; Remote program resolution

(ert-deftest my-grip-remote-program-absolute ()
  (let ((my/grip-remote-go-grip-command "/opt/go-grip"))
    (should (equal (my/grip--remote-program "/ssh:example:/tmp/")
                   "/opt/go-grip"))
    (should (equal (my/grip--remote-program-tramp-path "/ssh:example:/tmp/")
                   "/ssh:example:/opt/go-grip"))))

(ert-deftest my-grip-remote-program-bare ()
  (let ((my/grip-remote-go-grip-command "go-grip"))
    (should (equal (my/grip--remote-program "/ssh:example:/tmp/")
                   "go-grip"))
    (should-not (my/grip--remote-program-tramp-path "/ssh:example:/tmp/"))
    (should (my/grip--remote-executable-p "/ssh:example:/tmp/"))))

;;; Ports and backend selection

(ert-deftest my-grip-find-free-local-port ()
  (let ((port (my/grip--find-free-local-port)))
    (should (integerp port))
    (should (> port 0))
    (should (<= port 65535))))

(ert-deftest my-grip-use-port-map-p ()
  (with-temp-buffer
    (setq buffer-file-name "/ssh:example:/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'port-map))
      (should (my/grip--use-port-map-p)))
    (let ((my/grip-remote-preview-backend 'staging))
      (should-not (my/grip--use-port-map-p)))
    (setq buffer-file-name "/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'port-map))
      (should-not (my/grip--use-port-map-p)))))

;;; Sessions and dispatch

(ert-deftest my-grip-session-for ()
  (let* ((session (list (current-buffer) 'tunnel-process 'remote-process))
         (my/grip--port-map-sessions (list session)))
    (should (eq (my/grip--session-for 'tunnel-process) session))
    (should (eq (my/grip--session-for 'remote-process) session))
    (should-not (my/grip--session-for 'other-process))))

(ert-deftest my-grip-start-advice-dispatches-port-map ()
  (with-temp-buffer
    (setq buffer-file-name "/ssh:example:/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'port-map)
          (called nil))
      (cl-letf (((symbol-function 'my/grip--start-port-map)
                 (lambda () (setq called 'port-map)))
                ((symbol-function 'grip-stop-preview)
                 (lambda () nil)))
        (my/grip-start-preview-advice
         (lambda (&rest _) (setq called 'staging)))
        (should (eq called 'port-map))))))

(ert-deftest my-grip-start-advice-dispatches-staging ()
  (with-temp-buffer
    (setq buffer-file-name "/ssh:example:/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'staging)
          (called nil))
      (my/grip-start-preview-advice
       (lambda (&rest _) (setq called 'staging)))
      (should (eq called 'staging)))))

(ert-deftest my-grip-start-advice-falls-back ()
  (with-temp-buffer
    (setq buffer-file-name "/ssh:example:/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'port-map)
          (my/grip-remote-port-map-fallback t)
          (called nil))
      (cl-letf (((symbol-function 'my/grip--start-port-map)
                 (lambda () (user-error "boom")))
                ((symbol-function 'grip-stop-preview)
                 (lambda () nil)))
        (my/grip-start-preview-advice
         (lambda (&rest _) (setq called 'staging)))
        (should (eq called 'staging))))))

(ert-deftest my-grip-start-advice-no-fallback ()
  (with-temp-buffer
    (setq buffer-file-name "/ssh:example:/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'port-map)
          (my/grip-remote-port-map-fallback nil))
      (cl-letf (((symbol-function 'my/grip--start-port-map)
                 (lambda () (user-error "boom")))
                ((symbol-function 'grip-stop-preview)
                 (lambda () nil)))
        (should-error
         (my/grip-start-preview-advice (lambda (&rest _) nil))
         :type 'user-error)))))

(ert-deftest my-grip-start-advice-dependency-error-no-fallback ()
  (with-temp-buffer
    (setq buffer-file-name "/ssh:example:/tmp/a.md")
    (let ((my/grip-remote-preview-backend 'port-map)
          (my/grip-remote-port-map-fallback t)
          (called nil))
      (cl-letf (((symbol-function 'my/grip--start-port-map)
                 (lambda ()
                   (my/grip--signal-dependency-error
                    "remote go-grip missing; install it")))
                ((symbol-function 'grip-stop-preview)
                 (lambda () nil)))
        (let ((err (should-error
                    (my/grip-start-preview-advice
                     (lambda (&rest _) (setq called 'staging)))
                    :type 'user-error)))
          (should-not called)
          (should (string-match-p "remote go-grip missing"
                                  (error-message-string err))))))))

(ert-deftest my-grip-start-advice-local-missing-command ()
  (let ((file (make-temp-file "grip-test-local-" nil ".md")))
    (unwind-protect
        (with-temp-buffer
          (setq buffer-file-name file
                major-mode 'markdown-mode)
          (let ((grip-command 'go-grip)
                (exec-path '("/nonexistent"))
                (opened nil)
                (grip--process nil)
                (grip--port 6418)
                (grip--preview-file nil))
            (cl-letf (((symbol-function 'grip--browse-url)
                       (lambda (url) (setq opened url)))
                      ((symbol-function 'start-process)
                       (lambda (&rest _) (error "start-process must not run"))))
              (let ((err (should-error (grip-mode 1) :type 'user-error)))
                (let ((message (error-message-string err)))
                  (should (string-match-p "local go-grip not found" message))
                  (should (string-match-p
                           "go install github.com/chrishrb/go-grip@latest" message))))
              (should-not opened)
              (should-not grip--process)
              (should-not (bound-and-true-p grip-mode))
              (should-not (bound-and-true-p my/grip--preview-workspace)))))
      (ignore-errors (delete-file file)))))

(ert-deftest my-grip-start-advice-local-missing-command-special-buffer ()
  (with-temp-buffer
    (setq major-mode 'markdown-mode)
    (let ((grip-command 'go-grip)
          (exec-path '("/nonexistent"))
          (opened nil)
          (grip--process nil)
          (grip--port 6418)
          (grip--preview-file nil))
      (cl-letf (((symbol-function 'grip--browse-url)
                 (lambda (url) (setq opened url)))
                ((symbol-function 'start-process)
                 (lambda (&rest _) (error "start-process must not run"))))
        (let ((err (should-error (grip-mode 1) :type 'user-error)))
          (let ((message (error-message-string err)))
            (should (string-match-p "local go-grip not found" message))
            (should (string-match-p "go install github.com/chrishrb/go-grip@latest"
                                    message))))
        (should-not opened)
        (should-not grip--process)
        (should-not (bound-and-true-p grip-mode))
        (should-not (bound-and-true-p my/grip--preview-workspace))))))

(ert-deftest my-grip-preview-remote-dependency-error-no-fallback ()
  (with-temp-buffer
    (setq default-directory "/ssh:example:/tmp/"
          major-mode 'markdown-mode)
    (let ((my/grip-remote-preview-backend 'port-map)
          (my/grip-remote-port-map-fallback t)
          (called nil))
      (cl-letf (((symbol-function 'my/grip-preview--start-remote)
                 (lambda (_base)
                   (my/grip--signal-dependency-error
                    "remote go-grip missing; install it")))
                ((symbol-function 'my/grip-preview--start-local)
                 (lambda () (setq called 'local))))
        (let ((err (should-error
                    (my/grip-preview--start-advice (lambda (&rest _) nil))
                    :type 'user-error)))
          (should-not called)
          (should (string-match-p "remote go-grip missing"
                                  (error-message-string err))))))))

(ert-deftest my-grip-check-remote-prerequisites-reports-install-hint ()
  (let ((grip-command 'go-grip)
        (my/grip-remote-go-grip-command "~/.local/bin/go-grip"))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (command)
                 (and (equal command "ssh") "/usr/bin/ssh")))
              ((symbol-function 'my/grip--ssh-spec)
               (lambda (_) '("example" nil nil)))
              ((symbol-function 'my/grip--remote-executable-p)
               (lambda (_) nil)))
      (let ((err (should-error
                  (my/grip--check-remote-prerequisites "/ssh:example:/tmp/")
                  :type 'user-error)))
        (let ((message (error-message-string err)))
          (should (string-match-p "remote go-grip not found" message))
          (should (string-match-p
                   "go install github.com/chrishrb/go-grip@latest" message))
          (should (string-match-p "my/grip-deploy-remote-go-grip" message)))))))

(ert-deftest my-grip-check-remote-prerequisites-old-version-hint ()
  (let ((grip-command 'go-grip)
        (my/grip-remote-go-grip-command "~/.local/bin/go-grip"))
    (cl-letf (((symbol-function 'executable-find)
               (lambda (command)
                 (and (equal command "ssh") "/usr/bin/ssh")))
              ((symbol-function 'my/grip--ssh-spec)
               (lambda (_) '("example" nil nil)))
              ((symbol-function 'my/grip--remote-executable-p)
               (lambda (_) t))
              ((symbol-function 'my/grip--remote-version)
               (lambda (_) "0.10.0")))
      (let ((err (should-error
                  (my/grip--check-remote-prerequisites "/ssh:example:/tmp/")
                  :type 'user-error)))
        (let ((message (error-message-string err)))
          (should (string-match-p "remote go-grip >= 0.11.0 required" message))
          (should (string-match-p "my/grip-deploy-remote-go-grip" message)))))))

(ert-deftest my-grip-set-remote-backend ()
  (let ((my/grip-remote-preview-backend 'port-map))
    (my/grip--set-remote-preview-backend 'staging)
    (should (eq my/grip-remote-preview-backend 'staging)))
  (with-temp-buffer
    (let ((my/grip-remote-preview-backend 'port-map))
      (my/grip--set-remote-preview-backend 'staging t)
      (should (eq (buffer-local-value
                   'my/grip-remote-preview-backend (current-buffer))
                  'staging)))))

(ert-deftest my-grip-start-tunnel-delegates ()
  (let ((captured nil))
    (cl-letf (((symbol-function 'tramp-ssh-open-tunnel)
               (lambda (path &rest args)
                 (setq captured (cons path args))
                 'fake-tunnel)))
      (should (eq (my/grip--start-tunnel "/ssh:example:/tmp/" 9000 80)
                  'fake-tunnel))
      (should (equal (car captured) "/ssh:example:/tmp/"))
      (should (eq (plist-get (cdr captured) :direction) 'local))
      (should (= (plist-get (cdr captured) :local-port) 9000))
      (should (= (plist-get (cdr captured) :remote-port) 80))
      (should-not (plist-get (cdr captured) :shared)))))

(ert-deftest my-grip-teardown-port-map-once ()
  (with-temp-buffer
    (let* ((guard (make-pipe-process
                   :name (my/grip--unique-process-name "grip-test-guard")
                   :noquery t))
           (tunnel 'fake-tunnel)
           (close-count 0)
           (remove-count 0)
           (my/grip--port-map-sessions
            (list (list (current-buffer) tunnel guard nil))))
      (unwind-protect
          (progn
            (setq-local my/grip--port-map-active t
                        my/grip--port-map-tunnel tunnel
                        my/grip--port-map-guard guard
                        my/grip--port-map-remote-process nil
                        my/grip--port-map-remote-port 80
                        my/grip--port-map-local-port 9000
                        grip--process guard
                        grip--port 9000)
            (process-put guard 'my/grip-buffer (current-buffer))
            (cl-letf (((symbol-function 'tramp-ssh-tunnel-p)
                       (lambda (object) (and object t)))
                      ((symbol-function 'tramp-ssh-tunnel-remove-watch)
                       (lambda (&rest _) (setq remove-count (1+ remove-count))))
                      ((symbol-function 'tramp-ssh-tunnel-close)
                       (lambda (&rest _) (setq close-count (1+ close-count)))))
              (my/grip--teardown-port-map 'test)
              (my/grip--teardown-port-map 'again))
            (should (= close-count 1))
            (should (= remove-count 1))
            (should-not (process-live-p guard))
            (should-not my/grip--port-map-active)
            (should-not my/grip--port-map-tunnel)
            (should-not my/grip--port-map-guard)
            (should-not grip--process)
            (should-not my/grip--port-map-sessions))
        (when (process-live-p guard)
          (delete-process guard))))))

(ert-deftest my-grip-guard-sentinel-tears-down ()
  (with-temp-buffer
    (let* ((guard (make-pipe-process
                   :name (my/grip--unique-process-name "grip-test-guard")
                   :noquery t))
           (tunnel 'fake-tunnel)
           (close-count 0)
           (my/grip--port-map-sessions
            (list (list (current-buffer) tunnel guard nil))))
      (unwind-protect
          (progn
            (setq-local my/grip--port-map-active t
                        my/grip--port-map-tunnel tunnel
                        my/grip--port-map-guard guard)
            (process-put guard 'my/grip-buffer (current-buffer))
            (cl-letf (((symbol-function 'tramp-ssh-tunnel-p)
                       (lambda (object) (and object t)))
                      ((symbol-function 'tramp-ssh-tunnel-remove-watch)
                       (lambda (&rest _) nil))
                      ((symbol-function 'tramp-ssh-tunnel-close)
                       (lambda (&rest _) (setq close-count (1+ close-count)))))
              (my/grip--port-map-guard-sentinel guard "killed\n"))
            (should (= close-count 1))
            (should-not my/grip--port-map-active))
        (when (process-live-p guard)
          (delete-process guard))))))

(ert-deftest my-grip-tunnel-watch-tears-down ()
  (with-temp-buffer
    (let* ((tunnel 'fake-tunnel)
           (close-count 0)
           (my/grip--port-map-sessions
            (list (list (current-buffer) tunnel nil nil))))
      (setq-local my/grip--port-map-active t
                  my/grip--port-map-tunnel tunnel)
      (cl-letf (((symbol-function 'tramp-ssh-tunnel-p)
                 (lambda (object) (and object t)))
                ((symbol-function 'tramp-ssh-tunnel-remove-watch)
                 (lambda (&rest _) nil))
                ((symbol-function 'tramp-ssh-tunnel-close)
                 (lambda (&rest _) (setq close-count (1+ close-count)))))
        (my/grip--port-map-tunnel-watch tunnel "killed\n"))
      (should (= close-count 1))
      (should-not my/grip--port-map-active))))

(provide 'test-grip-remote)
;;; test-grip-remote.el ends here
