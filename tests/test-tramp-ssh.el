;;; test-tramp-ssh.el --- Tests for tramp-ssh -*- lexical-binding: t; -*-

;;; Commentary:
;; Run with:
;;   emacs -Q --batch -L ~/.conf.d \
;;     -l ~/.conf.d/tests/test-tramp-ssh.el \
;;     -f ert-run-tests-batch-and-exit

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'tramp-ssh)

(defun test-tramp-ssh--fake-forward
    (target direction local-host local-port remote-host remote-port)
  "Create a fake ready forward with a pipe process."
  (let ((process (make-pipe-process
                  :name (tramp-ssh--unique-process-name "test-tramp-ssh")
                  :noquery t))
        (buffer (generate-new-buffer " *test-tramp-ssh*")))
    (tramp-ssh--make-forward
     :target target
     :direction direction
     :local-host local-host
     :local-port local-port
     :remote-host remote-host
     :remote-port remote-port
     :process process
     :buffer buffer
     :socket nil
     :state 'ready
     :refcount 0
     :handles nil
     :closing-p nil
     :created-at (float-time))))

(defmacro test-tramp-ssh--with-mocks (&rest body)
  "Run BODY with process and control operations mocked."
  (declare (indent 0))
  `(cl-letf (((symbol-function 'tramp-ssh--control-command)
              (lambda (&rest _) (cons 0 ""))))
     (unwind-protect
         (progn ,@body)
       (tramp-ssh-close-all-tunnels))))

;;; Target parsing

(ert-deftest test-tramp-ssh-target-ssh ()
  (let ((target (tramp-ssh-target-from-path "/ssh:example:/tmp/")))
    (should (equal (tramp-ssh-target-method target) "ssh"))
    (should (equal (tramp-ssh-target-host target) "example"))
    (should-not (tramp-ssh-target-user target))
    (should-not (tramp-ssh-target-port target))))

(ert-deftest test-tramp-ssh-target-user-port ()
  (let ((target (tramp-ssh-target-from-path
                 "/ssh:user@example#2022:/tmp/")))
    (should (equal (tramp-ssh-target-user target) "user"))
    (should (equal (tramp-ssh-target-port target) "2022"))))

(ert-deftest test-tramp-ssh-target-rpc ()
  (skip-unless (assoc "rpc" tramp-methods))
  (let ((target (tramp-ssh-target-from-path "/rpc:example:/tmp/")))
    (should (equal (tramp-ssh-target-method target) "rpc"))
    (should (equal (tramp-ssh-target-host target) "example"))))

(ert-deftest test-tramp-ssh-target-rejects-docker ()
  (should-error (tramp-ssh-target-from-path "/docker:container:/tmp/")
                :type 'tramp-ssh-unsupported-path))

(ert-deftest test-tramp-ssh-target-rejects-hop ()
  (should-error
   (tramp-ssh-target-from-path "/ssh:host1|sudo:root@host2:/tmp/")
   :type 'tramp-ssh-unsupported-path))

(ert-deftest test-tramp-ssh-target-rejects-bad-port ()
  (should-error (tramp-ssh-target-from-path "/ssh:example#0:/tmp/")
                :type 'tramp-ssh-configuration-error))

;;; Path helpers

(ert-deftest test-tramp-ssh-localname-and-remote-name ()
  (should (equal (tramp-ssh-localname "/ssh:example:/tmp/a")
                 "/tmp/a"))
  (should (equal (tramp-ssh-remote-name "/ssh:example:/tmp/a" "/x")
                 "/ssh:example:/x")))

(ert-deftest test-tramp-ssh-remote-command-absolute-and-bare ()
  (should (equal (tramp-ssh-remote-command "/ssh:example:/tmp/"
                                          "/opt/go-grip")
                 "/opt/go-grip"))
  (should (equal (tramp-ssh-remote-command "/ssh:example:/tmp/"
                                          "go-grip")
                 "go-grip"))
  (should (equal (tramp-ssh-remote-command-file "/ssh:example:/tmp/"
                                               "/opt/go-grip")
                 "/ssh:example:/opt/go-grip"))
  (should-not (tramp-ssh-remote-command-file "/ssh:example:/tmp/"
                                            "go-grip")))

(ert-deftest test-tramp-ssh-remote-command-tilde ()
  "Integration test for remote `~' expansion.
Set TRAMP_SSH_TEST_PATH to a live TRAMP path and load the matching
TRAMP backend before running this test."
  (skip-unless (getenv "TRAMP_SSH_TEST_PATH"))
  (let* ((path (getenv "TRAMP_SSH_TEST_PATH"))
         (command "~/.local/bin/go-grip")
         (expanded (tramp-ssh-remote-command path command)))
    (should (stringp expanded))
    (should (string-prefix-p "/" expanded))
    (should-not (string-prefix-p "~" expanded))))

(ert-deftest test-tramp-ssh-command-executable-bare-assumed ()
  (should (tramp-ssh-remote-command-executable-p "/ssh:example:/tmp/"
                                                "go-grip")))

;;; Validation

(ert-deftest test-tramp-ssh-ipv4-literal ()
  (should (tramp-ssh--ipv4-literal-p "127.0.0.1"))
  (should (tramp-ssh--ipv4-literal-p "192.168.1.20"))
  (should-not (tramp-ssh--ipv4-literal-p "localhost"))
  (should-not (tramp-ssh--ipv4-literal-p "999.1.1.1")))

(ert-deftest test-tramp-ssh-bind-host-rejects-hostname ()
  (should-error (tramp-ssh--validate-bind-host "localhost" "Bind host")
                :type 'tramp-ssh-configuration-error))

(ert-deftest test-tramp-ssh-bind-host-allows-opt-in-ipv4 ()
  (let ((tramp-ssh-allow-non-loopback t))
    (should (equal (tramp-ssh--validate-bind-host "192.168.1.20"
                                                  "Bind host")
                   "192.168.1.20"))))

(ert-deftest test-tramp-ssh-options-reject-mandatory ()
  (let ((tramp-ssh-options '("BatchMode=no")))
    (should-error (tramp-ssh--validated-user-options)
                  :type 'tramp-ssh-configuration-error)))

(ert-deftest test-tramp-ssh-options-accept-overridable ()
  (let ((tramp-ssh-options '("ConnectTimeout=10")))
    (should (equal (tramp-ssh--validated-user-options)
                   '("ConnectTimeout=10")))))

;;; Command construction

(ert-deftest test-tramp-ssh-forward-arguments ()
  (should (equal (tramp-ssh--forward-arguments
                  'local "127.0.0.1" 8080 "127.0.0.1" 80)
                 '("-L" "127.0.0.1:8080:127.0.0.1:80")))
  (should (equal (tramp-ssh--forward-arguments
                  'remote "127.0.0.1" 9000 "127.0.0.1" 9000)
                 '("-R" "127.0.0.1:9000:127.0.0.1:9000"))))

(ert-deftest test-tramp-ssh-command-order ()
  (let* ((target (tramp-ssh-target-from-path
                  "/ssh:user@example#2022:/tmp/"))
         (command (tramp-ssh--ssh-command
                   "ssh" '("ConnectTimeout=10") target "/tmp/sock")))
    (should (equal (seq-take command 8)
                   '("ssh" "-M" "-S" "/tmp/sock" "-N" "-T"
                     "-o" "BatchMode=yes")))
    (should (member "-o" command))
    (should (member "ExitOnForwardFailure=yes" command))
    (should (member "ConnectTimeout=10" command))
    (should (member "ServerAliveInterval=30" command))
    (should (equal (last command 5)
                   '("-l" "user" "-p" "2022" "example")))
    (should-not (member "-L" command))
    (should-not (member "-R" command))))

;;; Ports

(ert-deftest test-tramp-ssh-free-port ()
  (let ((port (tramp-ssh-find-free-local-port)))
    (should (integerp port))
    (should (> port 0))
    (should (<= port 65535))))

;;; Tunnels

(ert-deftest test-tramp-ssh-open-and-close ()
  (test-tramp-ssh--with-mocks
    (cl-letf (((symbol-function 'tramp-ssh--start-forward)
               (lambda (target direction local-host local-port
                        remote-host remote-port _timeout _name-prefix)
                 (test-tramp-ssh--fake-forward
                  target direction local-host local-port
                  remote-host remote-port))))
      (let* ((tunnel (tramp-ssh-open-tunnel
                      "/ssh:example:/tmp/"
                      :direction 'remote
                      :local-port 9000))
             (forward (tramp-ssh-tunnel-forward tunnel)))
        (should (tramp-ssh-tunnel-live-p tunnel))
        (should (= (tramp-ssh--forward-refcount forward) 1))
        (tramp-ssh-tunnel-close tunnel)
        (should-not (tramp-ssh-tunnel-live-p tunnel))
        (should (eq (tramp-ssh--forward-state forward) 'closed))))))

(ert-deftest test-tramp-ssh-shared-refcount ()
  (test-tramp-ssh--with-mocks
    (let ((starts 0))
      (cl-letf (((symbol-function 'tramp-ssh--start-forward)
                 (lambda (target direction local-host local-port
                          remote-host remote-port _timeout _name-prefix)
                   (setq starts (1+ starts))
                   (test-tramp-ssh--fake-forward
                    target direction local-host local-port
                    remote-host remote-port))))
        (let* ((a (tramp-ssh-open-tunnel
                   "/ssh:example:/tmp/"
                   :direction 'remote :local-port 9001 :shared t))
               (b (tramp-ssh-open-tunnel
                   "/ssh:example:/tmp/"
                   :direction 'remote :local-port 9001 :shared t))
               (forward (tramp-ssh-tunnel-forward a)))
          (should (= starts 1))
          (should (eq forward (tramp-ssh-tunnel-forward b)))
          (should (= (tramp-ssh--forward-refcount forward) 2))
          (tramp-ssh-tunnel-close a)
          (should (= (tramp-ssh--forward-refcount forward) 1))
          (should (tramp-ssh-tunnel-live-p b))
          (tramp-ssh-tunnel-close b)
          (should (eq (tramp-ssh--forward-state forward) 'closed)))))))

(ert-deftest test-tramp-ssh-non-shared-creates-new ()
  (test-tramp-ssh--with-mocks
    (let ((starts 0))
      (cl-letf (((symbol-function 'tramp-ssh--start-forward)
                 (lambda (target direction local-host local-port
                          remote-host remote-port _timeout _name-prefix)
                   (setq starts (1+ starts))
                   (test-tramp-ssh--fake-forward
                    target direction local-host local-port
                    remote-host remote-port))))
        (let ((a (tramp-ssh-open-tunnel
                  "/ssh:example:/tmp/"
                  :direction 'remote :local-port 9002))
              (b (tramp-ssh-open-tunnel
                  "/ssh:example:/tmp/"
                  :direction 'remote :local-port 9002)))
          (should (= starts 2))
          (should-not (eq (tramp-ssh-tunnel-forward a)
                          (tramp-ssh-tunnel-forward b)))
          (tramp-ssh-tunnel-close a)
          (tramp-ssh-tunnel-close b))))))

(ert-deftest test-tramp-ssh-auto-port-retries-bind-failure ()
  (test-tramp-ssh--with-mocks
    (let ((starts 0)
          (ports '(40000 40001)))
      (cl-letf (((symbol-function 'tramp-ssh-find-free-local-port)
                 (lambda () (pop ports)))
                ((symbol-function 'tramp-ssh--start-forward)
                 (lambda (target direction local-host local-port
                          remote-host remote-port _timeout _name-prefix)
                   (setq starts (1+ starts))
                   (if (= starts 1)
                       (signal 'tramp-ssh-bind-error
                               (list "Address already in use"))
                     (test-tramp-ssh--fake-forward
                      target direction local-host local-port
                      remote-host remote-port)))))
        (let ((tunnel (tramp-ssh-open-tunnel
                       "/ssh:example:/tmp/"
                       :direction 'local
                       :remote-port 80)))
          (should (= starts 2))
          (should (= (tramp-ssh-tunnel-local-port tunnel) 40001))
          (tramp-ssh-tunnel-close tunnel))))))

(ert-deftest test-tramp-ssh-non-bind-error-not-retried ()
  (test-tramp-ssh--with-mocks
    (let ((starts 0))
      (cl-letf (((symbol-function 'tramp-ssh-find-free-local-port)
                 (lambda () 40002))
                ((symbol-function 'tramp-ssh--start-forward)
                 (lambda (&rest _)
                   (setq starts (1+ starts))
                   (signal 'tramp-ssh-forward-error
                           (list "Permission denied")))))
        (should-error
         (tramp-ssh-open-tunnel "/ssh:example:/tmp/"
                                :direction 'local :remote-port 80)
         :type 'tramp-ssh-forward-error)
        (should (= starts 1))))))

(ert-deftest test-tramp-ssh-watch-on-death ()
  (test-tramp-ssh--with-mocks
    (cl-letf (((symbol-function 'tramp-ssh--start-forward)
               (lambda (target direction local-host local-port
                        remote-host remote-port _timeout _name-prefix)
                 (test-tramp-ssh--fake-forward
                  target direction local-host local-port
                  remote-host remote-port))))
      (let* ((tunnel (tramp-ssh-open-tunnel
                      "/ssh:example:/tmp/"
                      :direction 'remote :local-port 9003))
             (forward (tramp-ssh-tunnel-forward tunnel))
             (events nil))
        (tramp-ssh-tunnel-add-watch
         tunnel (lambda (handle event)
                  (push (list handle event) events)))
        (tramp-ssh--forward-died forward "killed\n")
        (should (= (length events) 1))
        (should-not (tramp-ssh-tunnel-live-p tunnel))
        (should (eq (tramp-ssh--forward-state forward) 'failed))
        (tramp-ssh-tunnel-close tunnel)
        (should-not (tramp-ssh-tunnel-live-p tunnel))))))

(ert-deftest test-tramp-ssh-double-close-is-idempotent ()
  (test-tramp-ssh--with-mocks
    (cl-letf (((symbol-function 'tramp-ssh--start-forward)
               (lambda (target direction local-host local-port
                        remote-host remote-port _timeout _name-prefix)
                 (test-tramp-ssh--fake-forward
                  target direction local-host local-port
                  remote-host remote-port))))
      (let ((tunnel (tramp-ssh-open-tunnel
                     "/ssh:example:/tmp/"
                     :direction 'remote :local-port 9004)))
        (tramp-ssh-tunnel-close tunnel)
        (tramp-ssh-tunnel-close tunnel)
        (should (= (tramp-ssh--forward-refcount
                    (tramp-ssh-tunnel-forward tunnel))
                   0))))))

(ert-deftest test-tramp-ssh-close-all-idempotent ()
  (test-tramp-ssh--with-mocks
    (tramp-ssh-close-all-tunnels)
    (tramp-ssh-close-all-tunnels)
    (should (= (hash-table-count tramp-ssh--forwards) 0))))

;;; Socket security

(ert-deftest test-tramp-ssh-socket-directory-rejects-group-writable ()
  (let* ((dir (make-temp-file "tramp-ssh-test-" t)))
    (unwind-protect
        (progn
          (set-file-modes dir #o755)
          (let ((tramp-ssh-socket-directory dir))
            (should-error (tramp-ssh--ensure-socket-directory)
                          :type 'tramp-ssh-configuration-error)))
      (delete-directory dir t))))

(ert-deftest test-tramp-ssh-socket-directory-accepts-0700 ()
  (let* ((dir (make-temp-file "tramp-ssh-test-" t)))
    (unwind-protect
        (progn
          (set-file-modes dir #o700)
          (let ((tramp-ssh-socket-directory dir))
            (should (equal (tramp-ssh--ensure-socket-directory) dir))))
      (delete-directory dir t))))

(ert-deftest test-tramp-ssh-socket-directory-rejects-symlink ()
  (let* ((real (make-temp-file "tramp-ssh-real-" t))
         (link (make-temp-file "tramp-ssh-link-")))
    (unwind-protect
        (progn
          (set-file-modes real #o700)
          (delete-file link)
          (make-symbolic-link real link)
          (let ((tramp-ssh-socket-directory link))
            (should-error (tramp-ssh--ensure-socket-directory)
                          :type 'tramp-ssh-configuration-error)))
      (ignore-errors (delete-file link))
      (delete-directory real t))))

(ert-deftest test-tramp-ssh-socket-verification-rejects-regular-file ()
  (let* ((file (make-temp-file "tramp-ssh-sock-"))
         (target (tramp-ssh-target-from-path "/ssh:example:/tmp/")))
    (unwind-protect
        (progn
          (set-file-modes file #o600)
          (should-error (tramp-ssh--verify-socket file target)
                        :type 'tramp-ssh-configuration-error))
      (delete-file file))))

(ert-deftest test-tramp-ssh-forward-bind-classification ()
  (should (tramp-ssh--forward-bind-failure-p
           'local "bind [127.0.0.1]:9000: Address already in use"))
  (should (tramp-ssh--forward-bind-failure-p
           'local "Port forwarding failed"))
  (should (tramp-ssh--forward-bind-failure-p
           'remote "remote port forwarding failed for listen port 9000"))
  (should-not (tramp-ssh--forward-bind-failure-p
               'remote "administratively prohibited: open failed"))
  (should-not (tramp-ssh--forward-bind-failure-p 'local nil)))

(ert-deftest test-tramp-ssh-abort-master ()
  (let* ((forward (test-tramp-ssh--fake-forward
                   (tramp-ssh-target-from-path "/ssh:example:/tmp/")
                   'remote "127.0.0.1" 9000 "127.0.0.1" 9000))
         (process (tramp-ssh--forward-process forward)))
    (cl-letf (((symbol-function 'tramp-ssh--control-command)
               (lambda (&rest _) (cons 0 ""))))
      (should (tramp-ssh--abort-master forward))
      (should-not (process-live-p process)))))

(ert-deftest test-tramp-ssh-remote-listener-status-types ()
  (let ((target (tramp-ssh-target-from-path "/ssh:example:/tmp/")))
    (cl-letf (((symbol-function 'tramp-ssh--run-remote-command)
               (lambda (&rest _) (cons 0 ""))))
      (should (eq (tramp-ssh--remote-listener-ready-p
                   "/tmp/sock" target 9000)
                  'ready)))
    (cl-letf (((symbol-function 'tramp-ssh--run-remote-command)
               (lambda (&rest _) (cons "0" ""))))
      (should (eq (tramp-ssh--remote-listener-ready-p
                   "/tmp/sock" target 9000)
                  'ready)))
    (cl-letf (((symbol-function 'tramp-ssh--run-remote-command)
               (lambda (&rest _) (cons 2 ""))))
      (should (eq (tramp-ssh--remote-listener-ready-p
                   "/tmp/sock" target 9000)
                  'unverifiable)))
    (cl-letf (((symbol-function 'tramp-ssh--run-remote-command)
               (lambda (&rest _) (cons 'timeout ""))))
      (should (eq (tramp-ssh--remote-listener-ready-p
                   "/tmp/sock" target 9000)
                  'timeout)))
    (cl-letf (((symbol-function 'tramp-ssh--run-remote-command)
               (lambda (&rest _) (cons 1 ""))))
      (should (eq (tramp-ssh--remote-listener-ready-p
                   "/tmp/sock" target 9000)
                  'not-ready)))
    (cl-letf (((symbol-function 'tramp-ssh--run-remote-command)
               (lambda (&rest _) (cons nil ""))))
      (should (eq (tramp-ssh--remote-listener-ready-p
                   "/tmp/sock" target 9000)
                  'not-ready)))))

(provide 'test-tramp-ssh)
;;; test-tramp-ssh.el ends here
