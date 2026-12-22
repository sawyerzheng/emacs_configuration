;;; init-grip-remote.el --- Remote preview backends for grip-mode -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; This file adds two preview backends for TRAMP buffers:
;;
;;   port-map (default)
;;     Start go-grip on the remote host, bound to 127.0.0.1, then create an
;;     SSH local port forward.  The browser still opens a localhost URL.
;;     Because the remote go-grip serves the remote file's directory, relative
;;     images and other relative assets keep working.
;;
;;   staging
;;     Upstream grip-mode behavior: copy the remote file (or the exported Org
;;     Markdown) into a local temporary directory and run local go-grip.
;;
;; port-map requirements:
;;   - go-grip >= 0.11.0 on the remote host.  v0.11.0 is the first version
;;     where --host controls the listener address and --port=0 reports an
;;     ephemeral port.  Older versions bind all interfaces.
;;   - Non-interactive SSH access to the TRAMP host (key or ssh-agent).
;;   - TRAMP method rpc/ssh/scp/sftp without a multi-hop chain.
;;
;; SSH tunnel lifecycle is delegated to tramp-ssh.el; this file only
;; adapts grip-mode's preview/session state.
;;
;; Switch with `my/grip-toggle-remote-preview-backend' (C-u for a buffer-local
;; choice).  If port-map cannot start, it falls back to staging when
;; `my/grip-remote-port-map-fallback' is non-nil.
;;
;; The port-map backend deliberately reuses a few grip-mode internals
;; (`grip--process', `grip--port', `grip--preview-file', `grip--command' and
;; `grip--preview-1') so that `grip-browse-preview', `grip-restart-preview' and
;; `grip-mode' keep working.  It was written against grip-mode 2.5.1
;; (upstream commit 70e3a6e, which includes TRAMP staging support).

;;; Code:

(require 'subr-x)
(require 'tramp)
(require 'tramp-ssh)

(defgroup my/grip nil
  "Remote preview options for grip-mode."
  :group 'convenience)

(defcustom my/grip-remote-preview-backend 'port-map
  "Preview backend for remote files.

`port-map' runs go-grip on the remote host and forwards its loopback
port over SSH.  `staging' uses grip-mode's local temporary copy."
  :type '(choice (const :tag "Remote go-grip + SSH port map" port-map)
                 (const :tag "Local staging copy" staging))
  :group 'my/grip)

(defcustom my/grip-remote-go-grip-command "~/.local/bin/go-grip"
  "Remote go-grip command or path.

A value starting with \"~\" is expanded on the remote host.  An absolute
path is used as-is.  A bare name is resolved through the remote PATH."
  :type 'string
  :group 'my/grip)

(defcustom my/grip-remote-port-map-timeout 10
  "Seconds to wait for remote go-grip and the SSH tunnel."
  :type 'integer
  :group 'my/grip)

(defcustom my/grip-remote-port-map-fallback t
  "Fall back to the staging backend when port-map fails.
When nil, port-map errors are signalled to the caller instead."
  :type 'boolean
  :group 'my/grip)

(defcustom my/grip-remote-debug nil
  "Keep the remote go-grip output buffer.
Tunnel buffers are controlled by `tramp-ssh-debug'."
  :type 'boolean
  :group 'my/grip)

;;; Declarations for grip-mode internals used by this file.

(declare-function grip-mode "grip-mode" (&optional arg))
(declare-function grip-org-to-md "grip-mode" (&rest _))
(declare-function grip-stop-preview "grip-mode" ())
(declare-function grip-start-preview "grip-mode" ())
(declare-function grip-start-process "grip-mode" ())
(declare-function grip-restart-preview "grip-mode" ())
(declare-function grip--preview-1 "grip-mode" ())
(declare-function grip--refresh "grip-mode" (&rest _))

(define-error 'my/grip-dependency-error
  "Missing or unusable grip dependency"
  'user-error)

(defun my/grip--signal-dependency-error (format-string &rest args)
  "Signal `my/grip-dependency-error' with a formatted message."
  (signal 'my/grip-dependency-error
          (list (apply #'format format-string args))))

(defun my/grip--abort-preview-mode ()
  "Turn off `grip-mode' after a failed preview start."
  (when (bound-and-true-p grip-mode)
    (ignore-errors (grip-mode -1))))

(defun my/grip--rethrow-error (err)
  "Re-signal ERR, showing dependency errors as clean `user-error' messages."
  (if (eq (car err) 'my/grip-dependency-error)
      (user-error "%s" (cadr err))
    (signal (car err) (cdr err))))

(defvar grip-command)
(defvar grip-preview-host)
(defvar grip-real-time-refresh)
(defvar grip--command)
(defvar grip--port)
(defvar grip--preview-file)
(defvar grip--preview-directory)
(defvar grip--process)

;;; Buffer-local state.

(defvar-local my/grip--port-map-active nil)
(defvar-local my/grip--port-map-tunnel nil)
(defvar-local my/grip--port-map-guard nil)
(defvar-local my/grip--port-map-remote-process nil)
(defvar-local my/grip--port-map-remote-port nil)
(defvar-local my/grip--port-map-local-port nil)
(defvar-local my/grip--port-map-stopping nil)

(defvar my/grip--port-map-sessions nil
  "List of active port-map sessions: (BUFFER TUNNEL GUARD REMOTE-PROCESS).")

(defvar my/grip--version-cache (make-hash-table :test #'equal)
  "Cache of remote go-grip versions keyed by (PREFIX COMMAND).")

;;; Small utilities.

(defun my/grip--unique-process-name (prefix)
  "Return an unused process name starting with PREFIX."
  (let ((index 0) name)
    (while (get-process
            (setq name (format "%s-%d" prefix (setq index (1+ index))))))
    name))

(defun my/grip--process-output (object)
  "Return captured output for a process or `tramp-ssh-tunnel' handle."
  (cond
   ((tramp-ssh-tunnel-p object)
    (tramp-ssh-tunnel-output object))
   ((processp object)
    (let ((buffer (process-buffer object)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (string-trim
           (buffer-substring-no-properties (point-min) (point-max)))))))
   (t nil)))

(defun my/grip--parse-remote-port (text)
  "Return the port reported by go-grip in TEXT, or nil."
  (when (and text
             (string-match "http://[0-9.]+:\\([0-9]+\\)/" text))
    (string-to-number (match-string 1 text))))

(defun my/grip--remote-p ()
  "Return non-nil when the current buffer visits a remote file."
  (and buffer-file-name (file-remote-p buffer-file-name)))

(defun my/grip--use-port-map-p ()
  "Return non-nil when the current buffer should use the port-map backend."
  (and (my/grip--remote-p)
       (eq my/grip-remote-preview-backend 'port-map)))

(defun my/grip--find-free-local-port ()
  "Return a free TCP port on 127.0.0.1."
  (tramp-ssh-find-free-local-port))

;;; TRAMP and remote go-grip helpers.

(defun my/grip--ssh-spec (remote-dir)
  "Return (HOST USER PORT) for REMOTE-DIR.
Signal a user error when the TRAMP method cannot be reached over SSH."
  (let ((target (tramp-ssh-target-from-path remote-dir)))
    (list (tramp-ssh-target-host target)
          (tramp-ssh-target-user target)
          (tramp-ssh-target-port target))))

(defun my/grip--remote-program (remote-dir)
  "Return the remote program name for REMOTE-DIR.
The result has no TRAMP prefix, so it can be passed to
`start-file-process' and `process-file'."
  (tramp-ssh-remote-command remote-dir my/grip-remote-go-grip-command))

(defun my/grip--remote-program-tramp-path (remote-dir)
  "Return the TRAMP file name of the remote go-grip, or nil for a bare name."
  (tramp-ssh-remote-command-file remote-dir my/grip-remote-go-grip-command))

(defun my/grip--remote-executable-p (remote-dir)
  "Return non-nil when the remote go-grip is executable.
A bare command name is assumed to be resolvable through the remote PATH."
  (tramp-ssh-remote-command-executable-p
   remote-dir my/grip-remote-go-grip-command))

(defun my/grip--query-remote-version (remote-dir)
  "Return the remote go-grip version string for REMOTE-DIR, or nil."
  (let ((program (my/grip--remote-program remote-dir))
        (default-directory remote-dir))
    (condition-case nil
        (with-temp-buffer
          (let ((status (process-file program nil t nil "--version")))
            (goto-char (point-min))
            (when (and (zerop status)
                       (re-search-forward
                        "go-grip v\\([0-9]+\\.[0-9]+\\.[0-9]+\\)" nil t))
              (match-string 1))))
      (error nil))))

(defun my/grip--remote-version (remote-dir)
  "Return the cached remote go-grip version for REMOTE-DIR."
  (let* ((key (list (file-remote-p remote-dir)
                    my/grip-remote-go-grip-command))
         (cached (gethash key my/grip--version-cache 'missing)))
    (if (not (eq cached 'missing))
        cached
      (let ((version (my/grip--query-remote-version remote-dir)))
        (when version
          (puthash key version my/grip--version-cache))
        version))))

(defun my/grip--local-go-grip-version ()
  "Return the local go-grip version string, or nil."
  (let ((program (or (executable-find "go-grip")
                     (expand-file-name "~/go/bin/go-grip"))))
    (when (file-executable-p program)
      (with-temp-buffer
        (ignore-errors
          (call-process program nil t nil "--version"))
        (goto-char (point-min))
        (when (re-search-forward
               "go-grip v\\([0-9]+\\.[0-9]+\\.[0-9]+\\)" nil t)
          (match-string 1))))))

(defun my/grip--require-local-command ()
  "Signal a dependency error unless the configured local grip command exists."
  (pcase grip-command
    ('go-grip
     (unless (executable-find "go-grip")
       (my/grip--signal-dependency-error
        "grip: local go-grip not found in PATH; install go-grip >= 0.11.0 with `go install github.com/chrishrb/go-grip@latest` and add `$(go env GOPATH)/bin` to PATH")))
    ('grip
     (unless (executable-find "grip")
       (my/grip--signal-dependency-error
        "grip: local grip not found in PATH; install it with `uv tool install git+https://github.com/joeyespo/grip`")))
    ('mdopen
     (unless (executable-find "mdopen")
       (my/grip--signal-dependency-error
        "grip: local mdopen not found in PATH; install mdopen and add it to PATH")))
    ('auto
     (unless (or (executable-find "mdopen")
                 (executable-find "go-grip")
                 (executable-find "grip"))
       (my/grip--signal-dependency-error
        "grip: no local preview command found in PATH (mdopen, go-grip, or grip); install go-grip with `go install github.com/chrishrb/go-grip@latest` and add `$(go env GOPATH)/bin` to PATH")))))

(defun my/grip-start-process-advice (orig &rest args)
  "Check local grip dependencies before starting a local preview process."
  (condition-case err
      (progn
        (my/grip--require-local-command)
        (apply orig args))
    (my/grip-dependency-error
     (my/grip--abort-preview-mode)
     (my/grip--rethrow-error err))))

(defun my/grip--check-remote-prerequisites (remote-dir)
  "Signal a dependency error unless port-map can work for REMOTE-DIR."
  (unless (memq grip-command '(go-grip auto))
    (user-error
     "grip port-map: `grip-command' must be go-grip or auto (found: %s)"
     grip-command))
  (unless (executable-find "ssh")
    (my/grip--signal-dependency-error
     "grip port-map: local ssh not found in PATH; install an OpenSSH client to use remote preview"))
  (my/grip--ssh-spec remote-dir)
  (let ((remote-prefix (or (file-remote-p remote-dir) remote-dir)))
    (unless (my/grip--remote-executable-p remote-dir)
      (my/grip--signal-dependency-error
       "grip port-map: remote go-grip not found at %s on %s; install go-grip >= 0.11.0 on the remote host (`go install github.com/chrishrb/go-grip@latest`), or run M-x my/grip-deploy-remote-go-grip to copy the local binary, or customize my/grip-remote-go-grip-command"
       my/grip-remote-go-grip-command remote-prefix))
    (let ((version (my/grip--remote-version remote-dir)))
      (unless (and version (version<= "0.11.0" version))
        (my/grip--signal-dependency-error
         "grip port-map: remote go-grip >= 0.11.0 required (found: %s) on %s; install or upgrade it on the remote host (`go install github.com/chrishrb/go-grip@latest`), or run M-x my/grip-deploy-remote-go-grip"
         (or version "unknown") remote-prefix)))))

;;; Process startup.

(defun my/grip--start-remote-go-grip (md-dir md-file)
  "Start go-grip for MD-FILE in MD-DIR on the remote host."
  (let* ((program (my/grip--remote-program md-dir))
         (buffer (generate-new-buffer " *grip-remote*"))
         (name (my/grip--unique-process-name "grip-remote"))
         (default-directory md-dir))
    (condition-case err
        (start-file-process
         name buffer program
         "--host=127.0.0.1"
         "--port=0"
         "--log-level=info"
         "--browser=false"
         "--bounding-box=false"
         (file-name-nondirectory md-file))
      (error
       (kill-buffer buffer)
       (signal (car err) (cdr err))))))

(defun my/grip--wait-remote-port (proc timeout)
  "Wait for PROC to report its port, up to TIMEOUT seconds."
  (let ((deadline (+ (float-time) timeout))
        port)
    (while (and (not port)
                (< (float-time) deadline)
                (process-live-p proc))
      (accept-process-output proc 0.2)
      (setq port (my/grip--parse-remote-port
                  (my/grip--process-output proc))))
    (unless port
      (user-error "grip port-map: remote go-grip did not report a port: %s"
                  (or (my/grip--process-output proc) "no output")))
    port))

(defun my/grip--start-tunnel (md-dir local-port remote-port)
  "Start an SSH tunnel for MD-DIR from LOCAL-PORT to REMOTE-PORT.
Return a `tramp-ssh-tunnel' handle."
  (tramp-ssh-open-tunnel
   md-dir
   :direction 'local
   :local-port local-port
   :remote-port remote-port
   :timeout my/grip-remote-port-map-timeout
   :shared nil
   :name-prefix "grip-tunnel"))

;;; Lifecycle.

(defun my/grip--delete-process-and-buffer (proc)
  "Delete PROC and its buffer unless `my/grip-remote-debug' is non-nil."
  (when proc
    (let ((buffer (process-buffer proc)))
      (when (process-live-p proc)
        (delete-process proc))
      (when (and (buffer-live-p buffer)
                 (not my/grip-remote-debug))
        (kill-buffer buffer)))))

(defun my/grip--install-port-map-hooks ()
  "Install per-buffer hooks for a port-map preview."
  (add-hook 'kill-buffer-hook #'grip-stop-preview nil t)
  (add-hook 'kill-emacs-hook #'grip-stop-preview nil t))

(defun my/grip--remove-port-map-hooks ()
  "Remove hooks installed for a port-map preview."
  (remove-hook 'after-save-hook #'grip-org-to-md t)
  (remove-hook 'after-revert-hook #'grip-org-to-md t)
  (remove-hook 'after-change-functions #'grip--refresh t)
  (remove-hook 'after-save-hook #'grip--refresh t)
  (remove-hook 'kill-buffer-hook #'grip-stop-preview t)
  (remove-hook 'kill-emacs-hook #'grip-stop-preview t))

(defun my/grip--session-for (object)
  "Return the session entry associated with OBJECT, or nil.
OBJECT may be a `tramp-ssh-tunnel' handle, a guard process, or the
remote go-grip process."
  (let (found)
    (dolist (session my/grip--port-map-sessions)
      (when (or (eq object (nth 1 session))
                (eq object (nth 2 session))
                (eq object (nth 3 session)))
        (setq found session)))
    found))

(defun my/grip--session-buffer (session)
  "Return SESSION's live buffer, or nil."
  (let ((buffer (nth 0 session)))
    (when (buffer-live-p buffer) buffer)))

(defun my/grip--port-map-remote-sentinel (proc event)
  "Clean up a port-map session when remote go-grip PROC exits."
  (when (memq (process-status proc) '(exit signal))
    (let ((session (my/grip--session-for proc)))
      (when session
        (if-let* ((buffer (my/grip--session-buffer session)))
            (with-current-buffer buffer
              (unless my/grip--port-map-stopping
                (message "grip port-map: remote go-grip %s; cleaning up"
                         event)
                (my/grip--teardown-port-map event)))
          (ignore-errors (tramp-ssh-tunnel-close (nth 1 session)))
          (when (processp (nth 2 session))
            (ignore-errors (delete-process (nth 2 session))))
          (setq my/grip--port-map-sessions
                (delq session my/grip--port-map-sessions)))))))

(defun my/grip--port-map-tunnel-watch (tunnel event)
  "Clean up the port-map session when TUNNEL dies unexpectedly."
  (let ((session (my/grip--session-for tunnel)))
    (when session
      (if-let* ((buffer (my/grip--session-buffer session)))
          (with-current-buffer buffer
            (unless (or my/grip--port-map-stopping
                        (let ((guard (nth 2 session)))
                          (and (processp guard)
                               (process-get guard 'my/grip-guard-disarmed))))
              (message "grip port-map: tunnel %s; cleaning up" event)
              (my/grip--teardown-port-map event)))
        (ignore-errors (tramp-ssh-tunnel-close tunnel))
        (when (processp (nth 2 session))
          (ignore-errors (delete-process (nth 2 session))))
        (ignore-errors (my/grip--delete-process-and-buffer (nth 3 session)))
        (setq my/grip--port-map-sessions
              (delq session my/grip--port-map-sessions))))))

(defun my/grip--port-map-guard-sentinel (proc event)
  "Handle upstream deletion of the port-map guard process PROC."
  (unless (process-get proc 'my/grip-guard-disarmed)
    (let ((buffer (process-get proc 'my/grip-buffer)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (unless my/grip--port-map-stopping
            (message "grip port-map: guard %s; cleaning up" event)
            (my/grip--teardown-port-map event)))))))

(defun my/grip--teardown-port-map (&optional event)
  "Stop the current buffer's port-map preview exactly once.
EVENT is only used in the stop message."
  (when (and (not my/grip--port-map-stopping)
             my/grip--port-map-active)
    (let ((session (assq (current-buffer) my/grip--port-map-sessions))
          (tunnel my/grip--port-map-tunnel)
          (guard my/grip--port-map-guard)
          (remote my/grip--port-map-remote-process))
      (setq my/grip--port-map-stopping t)
      (unwind-protect
          (progn
            (my/grip--remove-port-map-hooks)
            (when tunnel
              (tramp-ssh-tunnel-remove-watch
               tunnel #'my/grip--port-map-tunnel-watch)
              (tramp-ssh-tunnel-close tunnel))
            (when (processp guard)
              (process-put guard 'my/grip-guard-disarmed t)
              (when (process-live-p guard)
                (delete-process guard)))
            (ignore-errors
              (my/grip--delete-process-and-buffer remote))
            (setq my/grip--port-map-active nil
                  my/grip--port-map-tunnel nil
                  my/grip--port-map-guard nil
                  my/grip--port-map-remote-process nil
                  my/grip--port-map-remote-port nil
                  my/grip--port-map-local-port nil
                  grip--process nil
                  grip--preview-file nil
                  grip--preview-directory nil
                  grip--port 6418)
            (when session
              (setq my/grip--port-map-sessions
                    (delq session my/grip--port-map-sessions)))
            (message "grip port-map: preview stopped%s"
                     (if event (format " (%s)" event) "")))
        (setq my/grip--port-map-stopping nil)))))

(defun my/grip--stop-port-map ()
  "Stop the current buffer's port-map preview."
  (my/grip--teardown-port-map 'stop))

(defun my/grip--cleanup-all-port-map-sessions ()
  "Kill all port-map processes.  Added to the global `kill-emacs-hook'."
  (dolist (session (copy-sequence my/grip--port-map-sessions))
    (let ((tunnel (nth 1 session))
          (guard (nth 2 session))
          (remote (nth 3 session)))
      (when tunnel
        (ignore-errors (tramp-ssh-tunnel-close tunnel)))
      (when (processp guard)
        (process-put guard 'my/grip-guard-disarmed t)
        (ignore-errors (delete-process guard)))
      (ignore-errors (my/grip--delete-process-and-buffer remote))))
  (setq my/grip--port-map-sessions nil))

(add-hook 'kill-emacs-hook #'my/grip--cleanup-all-port-map-sessions)

;;; Starting a port-map preview.

(defun my/grip--port-map-target-file (md-dir)
  "Return the remote Markdown file to preview.
MD-DIR is the directory of the current remote buffer."
  (cond
   ((derived-mode-p 'org-mode)
    (add-hook 'after-save-hook #'grip-org-to-md nil t)
    (add-hook 'after-revert-hook #'grip-org-to-md nil t)
    ;; Prevent grip-org-to-md from copying into a leftover staging file.
    (setq grip--preview-file nil)
    (let ((default-directory md-dir)
          (name nil))
      (setq name (grip-org-to-md))
      (unless name
        (user-error "grip port-map: Org export did not return a file"))
      (let ((file (expand-file-name name)))
        (unless (file-remote-p file)
          (user-error
           "grip port-map: Org export produced a local file: %s" file))
        file)))
   ((derived-mode-p 'markdown-mode 'markdown-ts-mode)
    (let ((file (expand-file-name buffer-file-name)))
      (unless (file-exists-p file)
        (user-error
         "grip port-map: remote file does not exist yet (save it first)"))
      file))
   (t
    (grip-mode -1)
    (user-error "`%s' not supported by grip preview" major-mode))))

(defun my/grip--activate-port-map (md-file remote-proc tunnel
                                           remote-port local-port)
  "Record an established port-map session for the current buffer.
TUNNEL is a `tramp-ssh-tunnel' handle.  `grip--process' is set to a
dedicated guard pipe process so upstream delete/stop paths never touch
the SSH master."
  (setq my/grip--port-map-active t
        my/grip--port-map-remote-process remote-proc
        my/grip--port-map-tunnel tunnel
        my/grip--port-map-remote-port remote-port
        my/grip--port-map-local-port local-port
        grip--command 'go-grip
        grip--port local-port
        grip--preview-file md-file)
  (setq-local grip-preview-host "127.0.0.1")
  (let ((guard (make-pipe-process
                :name (my/grip--unique-process-name "grip-guard")
                :noquery t)))
    (process-put guard 'my/grip-buffer (current-buffer))
    (set-process-sentinel guard #'my/grip--port-map-guard-sentinel)
    (setq my/grip--port-map-guard guard
          grip--process guard))
  (tramp-ssh-tunnel-add-watch tunnel #'my/grip--port-map-tunnel-watch)
  (push (list (current-buffer) tunnel my/grip--port-map-guard remote-proc)
        my/grip--port-map-sessions)
  (set-process-sentinel remote-proc #'my/grip--port-map-remote-sentinel)
  (my/grip--install-port-map-hooks))

(defun my/grip--abort-port-map (tunnel remote-proc)
  "Tear down a partially started port-map preview.
TUNNEL is a `tramp-ssh-tunnel' handle or nil."
  (let ((my/grip--port-map-stopping t))
    (when tunnel
      (tramp-ssh-tunnel-remove-watch
       tunnel #'my/grip--port-map-tunnel-watch)
      (ignore-errors (tramp-ssh-tunnel-close tunnel)))
    (ignore-errors (my/grip--delete-process-and-buffer remote-proc))
    (my/grip--remove-port-map-hooks)
    (setq my/grip--port-map-sessions
          (assq-delete-all (current-buffer) my/grip--port-map-sessions))
    (setq my/grip--port-map-active nil
          my/grip--port-map-tunnel nil
          my/grip--port-map-guard nil
          my/grip--port-map-remote-process nil
          my/grip--port-map-remote-port nil
          my/grip--port-map-local-port nil
          grip--process nil
          grip--preview-file nil
          grip--preview-directory nil)))

(defun my/grip--start-port-map-1 ()
  "Start the port-map preview for the current buffer."
  (let* ((remote-file (expand-file-name buffer-file-name))
         (remote-dir (file-name-directory remote-file))
         (md-file nil)
         (md-dir nil)
         (remote-proc nil)
         (tunnel nil)
         (remote-port nil)
         (local-port nil)
         (success nil))
    (unwind-protect
        (progn
          (unless (file-remote-p remote-file)
            (user-error "grip port-map: not a remote file"))
          (my/grip--check-remote-prerequisites remote-dir)
          (setq md-file (my/grip--port-map-target-file remote-dir)
                md-dir (file-name-directory md-file))
          (message "grip port-map: starting remote go-grip on %s..."
                   (file-remote-p md-dir))
          (setq remote-proc
                (my/grip--start-remote-go-grip md-dir md-file))
          (setq remote-port
                (my/grip--wait-remote-port
                 remote-proc my/grip-remote-port-map-timeout))
          (setq local-port (my/grip--find-free-local-port))
          (setq tunnel
                (my/grip--start-tunnel md-dir local-port remote-port))
          (my/grip--activate-port-map md-file remote-proc tunnel
                                      remote-port local-port)
          (let ((grip-real-time-refresh nil))
            (grip--preview-1))
          (setq success t))
      (unless success
        (my/grip--abort-port-map tunnel remote-proc)))))

(defun my/grip--start-port-map ()
  "Start or keep the current buffer's port-map preview."
  (if (and my/grip--port-map-active
           (tramp-ssh-tunnel-live-p my/grip--port-map-tunnel)
           (process-live-p my/grip--port-map-remote-process))
      (message "grip port-map: preview already running")
    (when my/grip--port-map-active
      (my/grip--stop-port-map))
    (my/grip--start-port-map-1)))

;;; Backend dispatch.

(defun my/grip-start-preview-advice (orig &rest args)
  "Dispatch `grip-start-preview' to the selected remote backend."
  (cond
   ((my/grip--use-port-map-p)
    (when (or my/grip--port-map-active
              (process-live-p grip--process))
      (grip-stop-preview))
    (condition-case err
        (my/grip--start-port-map)
      (error
       (if (and my/grip-remote-port-map-fallback
                (not (eq (car err) 'my/grip-dependency-error)))
           (progn
             (message
              "grip port-map failed: %s; falling back to staging"
              (error-message-string err))
             (let ((my/grip-remote-preview-backend 'staging))
               (apply orig args)))
         (my/grip--abort-preview-mode)
         (my/grip--rethrow-error err)))))
   (t
    (when my/grip--port-map-active
      (my/grip--stop-port-map))
    (apply orig args))))

(defun my/grip-stop-preview-advice (orig &rest args)
  "Stop a port-map preview, or delegate to the original stop function."
  (if my/grip--port-map-active
      (my/grip--stop-port-map)
    (apply orig args)))

(with-eval-after-load 'grip-mode
  ;; depth -10：位于 preview 包装（depth -20）内层，保证临时文档分支先执行。
  (unless (advice-member-p #'my/grip-start-preview-advice 'grip-start-preview)
    (advice-add 'grip-start-preview :around
                #'my/grip-start-preview-advice '((depth . -10))))
  (unless (advice-member-p #'my/grip-stop-preview-advice 'grip-stop-preview)
    (advice-add 'grip-stop-preview :around
                #'my/grip-stop-preview-advice '((depth . -10))))
  (unless (advice-member-p #'my/grip-start-process-advice 'grip-start-process)
    (advice-add 'grip-start-process :around #'my/grip-start-process-advice)))

;;; Toggle and diagnostics.

(defun my/grip--set-remote-preview-backend (backend &optional buffer-local)
  "Set the remote preview BACKEND.
With BUFFER-LOCAL non-nil, set it only for the current buffer."
  (unless (memq backend '(port-map staging))
    (user-error "Unknown grip remote backend: %s" backend))
  (if buffer-local
      (setq-local my/grip-remote-preview-backend backend)
    (setq my/grip-remote-preview-backend backend))
  (when (bound-and-true-p grip-mode)
    (grip-restart-preview))
  (message "grip remote backend: %s%s"
           backend (if buffer-local " (buffer-local)" "")))

(defun my/grip-toggle-remote-preview-backend (&optional arg)
  "Toggle the remote grip preview backend.
Without ARG, change the global default.  With a prefix argument, set a
buffer-local value for the current buffer."
  (interactive "P")
  (my/grip--set-remote-preview-backend
   (if (eq my/grip-remote-preview-backend 'port-map)
       'staging
     'port-map)
   arg))

(defun my/grip--remote-deploy-path (remote-dir)
  "Return the TRAMP path where go-grip should be deployed."
  (or (tramp-ssh-remote-command-file
       remote-dir my/grip-remote-go-grip-command)
      (tramp-ssh-remote-name
       remote-dir
       (concat (tramp-ssh-remote-home remote-dir)
               "/.local/bin/go-grip"))))

(defun my/grip-deploy-remote-go-grip ()
  "Copy the local go-grip binary to the current TRAMP host."
  (interactive)
  (let* ((remote-dir (or (and buffer-file-name
                              (file-name-directory
                               (expand-file-name buffer-file-name)))
                         (and (file-remote-p default-directory)
                              default-directory)
                         (user-error "Not in a TRAMP buffer")))
         (local-bin (or (executable-find "go-grip")
                        (expand-file-name "~/go/bin/go-grip")))
         (remote-bin (my/grip--remote-deploy-path remote-dir)))
    (unless (file-executable-p local-bin)
      (user-error "Local go-grip not found: %s" local-bin))
    (let ((local-version (my/grip--local-go-grip-version)))
      (unless (and local-version (version<= "0.11.0" local-version))
        (user-error
         "Local go-grip >= 0.11.0 required (found: %s)"
         (or local-version "unknown"))))
    (message "grip deploy: copying %s to %s ..." local-bin remote-bin)
    (make-directory (file-name-directory remote-bin) t)
    (copy-file local-bin remote-bin t)
    (set-file-modes remote-bin #o755)
    (setq my/grip--version-cache (make-hash-table :test #'equal))
    (let ((version (my/grip--query-remote-version remote-dir)))
      (if (and version (version<= "0.11.0" version))
          (message "grip deploy: remote go-grip %s ready" version)
        (user-error "grip deploy: remote go-grip is not usable: %s"
                    (or version "no version output"))))))

(defun my/grip-remote-clear-cache ()
  "Clear cached remote go-grip versions."
  (interactive)
  (setq my/grip--version-cache (make-hash-table :test #'equal))
  (message "grip remote version cache cleared"))

(defun my/grip-remote-diagnose ()
  "Display grip remote backend diagnostics."
  (interactive)
  (let* ((remote-dir (or (and buffer-file-name
                              (file-name-directory
                               (expand-file-name buffer-file-name)))
                         (and (file-remote-p default-directory)
                              default-directory)))
         (remote-prefix (and remote-dir (file-remote-p remote-dir)))
         (local-version (my/grip--local-go-grip-version))
         (remote-version
          (when remote-dir
            (condition-case err
                (my/grip--remote-version remote-dir)
              (error (format "error: %s" (error-message-string err))))))
         (ssh-spec
          (when remote-dir
            (condition-case err
                (my/grip--ssh-spec remote-dir)
              (error (error-message-string err))))))
    (with-output-to-temp-buffer "*grip-remote-diagnose*"
      (princ (format "backend: %s\n" my/grip-remote-preview-backend))
      (princ (format "remote: %s\n" (or remote-prefix "none")))
      (princ (format "local go-grip: %s\n" (or local-version "not found")))
      (princ (format "remote go-grip: %s\n" (or remote-version "not checked")))
      (princ (format "ssh spec: %S\n" ssh-spec))
      (princ (format "ssh executable: %s\n"
                     (or (executable-find "ssh") "not found")))
      (when my/grip--port-map-active
        (princ (format "active: local port %s -> remote port %s\n"
                       my/grip--port-map-local-port
                       my/grip--port-map-remote-port))))))

(provide 'init-grip-remote)
;;; init-grip-remote.el ends here
