;;; init-claude-code-ide-tramp.el --- TRAMP bridge for claude-code-ide -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; 为 claude-code-ide 的远程（TRAMP）项目补三项能力：
;;
;;   1. 把本地 WebSocket server 的端口通过 SSH `-R' 暴露到远端
;;      `127.0.0.1'，让远端 Claude Code 能连回 Emacs。
;;   2. 在远端 `~/.claude/ide/<port>.lock' 写一份 lockfile：workspace
;;      使用 plain remote path，不写本地 PID，保留 authToken。
;;   3. 把发往远端的 `at_mentioned' / `selection_changed' 通知中的
;;      TRAMP 路径翻译成 plain remote path。
;;
;; 远程 emacs-tools（HTTP MCP）默认关闭：入站路径翻译尚未实现，
;; 开启后 Claude 可能把 plain path 当本地路径处理。需要时设置
;; `my/claude-code-ide-tramp-enable-remote-tools' 为 t，并确保
;; `web-server' 已可用。
;;
;; 可靠性回收：
;;   - `claude-code-ide-mcp--stop-session' 或
;;     `claude-code-ide--cleanup-session' 时关闭 tunnel。
;;   - 远端 lockfile 不主动删除：check-then-unlink 存在与其它 session 的
;;     TOCTOU 竞态。lockfile 不写 pid，Claude 在端口不可达时会自行清理。
;;   - tunnel 本身由 `tramp-ssh' 的 watch/refcount 管理。

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'tramp-ssh)
(require 'claude-code-ide)
(require 'claude-code-ide-mcp)
(require 'claude-code-ide-mcp-server)

(defgroup my/claude-code-ide-tramp nil
  "claude-code-ide 的 TRAMP 远程桥接。"
  :group 'tools
  :prefix "my/claude-code-ide-tramp-")

(defcustom my/claude-code-ide-tramp-enabled t
  "非 nil 时为 TRAMP 项目启用远程 tunnel 和 lockfile 镜像。"
  :type 'boolean
  :group 'my/claude-code-ide-tramp)

(defcustom my/claude-code-ide-tramp-enable-remote-tools nil
  "非 nil 时也为远程 session 打开 emacs-tools HTTP MCP tunnel。
默认 nil，因为入站工具路径翻译尚未实现。"
  :type 'boolean
  :group 'my/claude-code-ide-tramp)

(defcustom my/claude-code-ide-tramp-timeout 10
  "等待远程 tunnel 就绪的秒数。"
  :type 'number
  :group 'my/claude-code-ide-tramp)

(defvar my/claude-code-ide-tramp--tunnels
  (make-hash-table :test #'equal)
  "session-id -> (:ws HANDLE :tools HANDLE)。")

;;; Path and JSON helpers

(defun my/claude-code-ide-tramp--remote-path-p (path)
  "Return non-nil when PATH is a supported TRAMP target."
  (and path
       (tramp-ssh-remote-p path)
       (condition-case nil
           (progn (tramp-ssh-target-from-path path) t)
         (error nil))))

(defun my/claude-code-ide-tramp--translate-value (value prefix)
  "Recursively translate TRAMP paths in VALUE using PREFIX."
  (cond
   ((stringp value)
    (let ((value-prefix (file-remote-p value)))
      (if (and value-prefix
               (string-prefix-p prefix value-prefix))
          (tramp-ssh-localname value)
        value)))
   ((consp value)
    (cons (my/claude-code-ide-tramp--translate-value (car value) prefix)
          (my/claude-code-ide-tramp--translate-value (cdr value) prefix)))
   ((vectorp value)
    (vconcat
     (mapcar (lambda (item)
               (my/claude-code-ide-tramp--translate-value item prefix))
             value)))
   (t value)))

(defun my/claude-code-ide-tramp--replace-localhost (value)
  "Recursively rewrite http://localhost: URLs in VALUE to 127.0.0.1."
  (cond
   ((stringp value)
    (if (string-prefix-p "http://localhost:" value)
        (concat "http://127.0.0.1:"
                (substring value (length "http://localhost:")))
      value))
   ((consp value)
    (cons (my/claude-code-ide-tramp--replace-localhost (car value))
          (my/claude-code-ide-tramp--replace-localhost (cdr value))))
   ((vectorp value)
    (vconcat
     (mapcar #'my/claude-code-ide-tramp--replace-localhost value)))
   (t value)))

(defun my/claude-code-ide-tramp--remote-lockfile-content (json-text project-dir)
  "Return remote lockfile JSON from local JSON-TEXT for PROJECT-DIR."
  (let ((data (json-parse-string json-text :object-type 'alist)))
    (setq data (assq-delete-all 'pid data))
    (setf (alist-get 'workspaceFolders data)
          (vector (tramp-ssh-localname project-dir)))
    (json-serialize data)))

(defun my/claude-code-ide-tramp--remote-lockfile-path (project-dir port)
  "Return the TRAMP path of the remote lockfile for PORT."
  (concat (tramp-ssh-remote-prefix project-dir)
          "~/.claude/ide/"
          (number-to-string port)
          ".lock"))

(defun my/claude-code-ide-tramp--read-remote-lockfile (path)
  "Read the remote lockfile at PATH as an alist, or nil."
  (when (file-exists-p path)
    (condition-case nil
        (with-temp-buffer
          (insert-file-contents path)
          (json-parse-string (buffer-string) :object-type 'alist))
      (error nil))))

(defun my/claude-code-ide-tramp--remote-owner-uid (project-dir)
  "Return the remote owner uid for PROJECT-DIR."
  (let* ((prefix (tramp-ssh-remote-prefix project-dir))
         (attrs (file-attributes (concat prefix "~/"))))
    (or (and attrs (file-attribute-user-id attrs))
        (signal 'tramp-ssh-configuration-error
                (list (format "Cannot determine remote owner for %S"
                              project-dir))))))

(defun my/claude-code-ide-tramp--ensure-remote-directory (dir owner-uid)
  "Ensure remote DIR is a private directory owned by OWNER-UID."
  (make-directory dir t)
  (let ((attrs (file-attributes dir)))
    (unless (and (file-directory-p dir)
                 (not (file-symlink-p dir))
                 attrs
                 (= (file-attribute-user-id attrs) owner-uid))
      (signal 'tramp-ssh-configuration-error
              (list (format "Unsafe remote directory %S" dir))))
    (unless (zerop (logand (file-modes dir) #o077))
      (set-file-modes dir #o700))
    dir))

(defun my/claude-code-ide-tramp--lockfile-directory (project-dir)
  "Return the private remote lockfile temp directory for PROJECT-DIR."
  (let* ((prefix (tramp-ssh-remote-prefix project-dir))
         (owner-uid (my/claude-code-ide-tramp--remote-owner-uid project-dir))
         (ide-dir (concat prefix "~/.claude/ide/"))
         (private-dir (concat ide-dir ".emacs-private/")))
    (my/claude-code-ide-tramp--ensure-remote-directory ide-dir owner-uid)
    (my/claude-code-ide-tramp--ensure-remote-directory
     private-dir owner-uid)
    private-dir))

(defun my/claude-code-ide-tramp--write-remote-file
    (path content project-dir)
  "Atomically write CONTENT to remote PATH in a private temp directory."
  ;; TRAMP-RPC probes a new remote file with file-truename and ACL/SELinux
  ;; capability commands.  The missing-file/spawn messages from those probes
  ;; are benign but very noisy; our own errors are signalled explicitly.
  (let ((inhibit-message t)
        (message-log-max 0)
        (owner-uid nil)
        (private-dir nil)
        (temp nil)
        (renamed nil))
    (unwind-protect
        (progn
          (setq owner-uid (my/claude-code-ide-tramp--remote-owner-uid project-dir)
                private-dir (my/claude-code-ide-tramp--lockfile-directory
                             project-dir)
                temp (make-temp-name (concat private-dir "lock-")))
          (with-temp-file temp
            (insert content))
          (set-file-modes temp #o600)
          (let ((attrs (file-attributes temp)))
            (unless (and attrs
                         (not (file-symlink-p temp))
                         (= (file-attribute-user-id attrs) owner-uid))
              (signal 'tramp-ssh-configuration-error
                      (list (format "Unsafe remote temp file %S" temp)))))
          (rename-file temp path t)
          (setq renamed t)
          (let ((attrs (file-attributes path)))
            (unless (and attrs
                         (not (file-symlink-p path))
                         (= (file-attribute-user-id attrs) owner-uid)
                         (zerop (logand (file-modes path) #o077)))
              (signal 'tramp-ssh-configuration-error
                      (list (format "Unsafe remote lockfile %S" path))))))
      (unless renamed
        (when temp
          (ignore-errors (delete-file temp)))))))

(defun my/claude-code-ide-tramp--mirror-lockfile (port project-dir)
  "Mirror the local lockfile for PORT to remote PROJECT-DIR."
  (when (and my/claude-code-ide-tramp-enabled
             (my/claude-code-ide-tramp--remote-path-p project-dir))
    (let* ((local-path (claude-code-ide-mcp--lockfile-path port))
           (remote-path (my/claude-code-ide-tramp--remote-lockfile-path
                         project-dir port))
           (json-text
            (with-temp-buffer
              (insert-file-contents local-path)
              (buffer-string)))
           (content
            (my/claude-code-ide-tramp--remote-lockfile-content
             json-text project-dir))
           (workspace (vector (tramp-ssh-localname project-dir)))
           (existing (my/claude-code-ide-tramp--read-remote-lockfile
                      remote-path)))
      (when (and existing
                 (alist-get 'workspaceFolders existing)
                 (not (equal (alist-get 'workspaceFolders existing)
                             workspace)))
        (signal 'tramp-ssh-configuration-error
                (list (format "Remote lockfile %s belongs to another workspace"
                              remote-path))))
      (make-directory (file-name-directory remote-path) t)
      (my/claude-code-ide-tramp--write-remote-file
       remote-path content project-dir))))

;;; Tunnel lifecycle

(defun my/claude-code-ide-tramp--close-session (session)
  "Close tunnels and remote lockfile for SESSION."
  (when session
    (let* ((session-id (claude-code-ide-mcp-session-session-id session))
           (entry (and session-id
                       (gethash session-id my/claude-code-ide-tramp--tunnels))))
      (when entry
        (when-let* ((ws (plist-get entry :ws)))
          (ignore-errors (tramp-ssh-tunnel-close ws)))
        (when-let* ((tools (plist-get entry :tools)))
          (ignore-errors (tramp-ssh-tunnel-close tools)))
        (remhash session-id my/claude-code-ide-tramp--tunnels)))))

(defun my/claude-code-ide-tramp--create-terminal-session-advice
    (orig buffer-name working-dir port continue resume session-id)
  "Open remote tunnels around `claude-code-ide--create-terminal-session'."
  (if (not (and my/claude-code-ide-tramp-enabled
                (my/claude-code-ide-tramp--remote-path-p working-dir)))
      (funcall orig buffer-name working-dir port continue resume session-id)
    (let ((ws-tunnel nil)
          (tools-tunnel nil)
          (success nil))
      (unwind-protect
          (progn
            (setq ws-tunnel
                  (tramp-ssh-open-tunnel
                   working-dir
                   :direction 'remote
                   :local-port port
                   :remote-port port
                   :timeout my/claude-code-ide-tramp-timeout
                   :shared nil
                   :name-prefix "claude-code-ide-ws"))
            (when my/claude-code-ide-tramp-enable-remote-tools
              (let ((tools-port (claude-code-ide-mcp-server-ensure-server)))
                (when tools-port
                  (setq tools-tunnel
                        (condition-case err
                            (tramp-ssh-open-tunnel
                             working-dir
                             :direction 'remote
                             :local-port tools-port
                             :remote-port tools-port
                             :timeout my/claude-code-ide-tramp-timeout
                             :shared t
                             :name-prefix "claude-code-ide-tools")
                          (error
                           (message
                            "claude-code-ide tramp: tools tunnel failed: %s"
                            (error-message-string err))
                           nil))))))
            (puthash session-id
                     (list :ws ws-tunnel :tools tools-tunnel)
                     my/claude-code-ide-tramp--tunnels)
            (let ((claude-code-ide-enable-mcp-server
                   (and tools-tunnel t))
                  (result nil))
              (setq result
                    (funcall orig buffer-name working-dir port
                             continue resume session-id))
              (setq success t)
              result))
        (unless success
          (when ws-tunnel
            (ignore-errors (tramp-ssh-tunnel-close ws-tunnel)))
          (when tools-tunnel
            (ignore-errors (tramp-ssh-tunnel-close tools-tunnel)))
          (remhash session-id my/claude-code-ide-tramp--tunnels))))))

(defun my/claude-code-ide-tramp--stop-session-advice (session)
  "Close session resources before `claude-code-ide-mcp--stop-session'."
  (my/claude-code-ide-tramp--close-session session))

(defun my/claude-code-ide-tramp--cleanup-session-advice
    (session &optional _buffer-dying)
  "Close session resources before `claude-code-ide--cleanup-session'."
  (my/claude-code-ide-tramp--close-session session))

;;; Lockfile and config advice

(defun my/claude-code-ide-tramp--read-local-file (path)
  "Return PATH's contents, or nil when it does not exist."
  (when (file-exists-p path)
    (with-temp-buffer
      (insert-file-contents path)
      (buffer-string))))

(defun my/claude-code-ide-tramp--call-with-lockfile-mutex (path function)
  "Serialize lockfile work for PATH among Emacs sessions using this module."
  (let* ((lock (concat path ".mutex"))
         (token (format "emacs-%d-%s" (emacs-pid)
                        (secure-hash
                         'sha256
                         (format "%s-%s-%s"
                                 (float-time)
                                 (random most-positive-fixnum)
                                 (emacs-pid)))))
         (deadline (+ (float-time) 2))
         (locked nil))
    (make-directory (file-name-directory lock) t)
    (while (and (not locked) (< (float-time) deadline))
      (condition-case nil
          (progn
            (make-symbolic-link token lock)
            (setq locked t))
        (file-error
         (sleep-for 0.05))))
    (unless locked
      (signal 'tramp-ssh-error
              (list (format "Cannot acquire lockfile mutex %S" lock))))
    (unwind-protect
        (progn
          (unless (equal (file-symlink-p lock) token)
            (signal 'tramp-ssh-error
                    (list (format "Lockfile mutex was replaced: %S" lock))))
          (funcall function))
      (when (equal (file-symlink-p lock) token)
        (ignore-errors (delete-file lock))))))

(defun my/claude-code-ide-tramp--create-lockfile-advice
    (orig port project-dir)
  "Mirror the lockfile after ORIG writes the local one.
Lockfile work is serialized per path.  On mirror failure, restore the
previous local state only when the current file is still the one this
call wrote."
  (let ((local (claude-code-ide-mcp--lockfile-path port)))
    (my/claude-code-ide-tramp--call-with-lockfile-mutex
     local
     (lambda ()
       (let* ((existed (file-exists-p local))
              (original (my/claude-code-ide-tramp--read-local-file local)))
         (funcall orig port project-dir)
         (let ((written (my/claude-code-ide-tramp--read-local-file local)))
           (condition-case err
               (my/claude-code-ide-tramp--mirror-lockfile port project-dir)
             (error
              (let ((current
                     (my/claude-code-ide-tramp--read-local-file local)))
                (when (equal current written)
                  (condition-case restore-err
                      (if existed
                          (with-temp-file local
                            (insert (or original "")))
                        (ignore-errors (delete-file local)))
                    (error
                     (message
                      "claude-code-ide tramp: lockfile rollback failed: %s"
                      (error-message-string restore-err))))))
              (signal (car err) (cdr err))))))))))

(defun my/claude-code-ide-tramp--get-config-advice
    (orig &optional session-id)
  "Rewrite the tools URL to 127.0.0.1 for remote sessions."
  (let ((config (funcall orig session-id)))
    (if (and session-id
             (gethash session-id my/claude-code-ide-tramp--tunnels))
        (my/claude-code-ide-tramp--replace-localhost config)
      config)))

(defun my/claude-code-ide-tramp--send-notification-advice
    (orig method params session)
  "Translate outbound TRAMP paths for remote SESSION."
  (let ((project-dir (claude-code-ide-mcp-session-project-dir session)))
    (if (and project-dir
             (tramp-ssh-remote-p project-dir))
        (funcall orig method
                 (my/claude-code-ide-tramp--translate-value
                  params (tramp-ssh-remote-prefix project-dir))
                 session)
      (funcall orig method params session))))

;;; Setup

(defun my/claude-code-ide-tramp-setup ()
  "Install claude-code-ide TRAMP advice."
  (unless (advice-member-p #'my/claude-code-ide-tramp--create-lockfile-advice
                           'claude-code-ide-mcp--create-lockfile)
    (advice-add 'claude-code-ide-mcp--create-lockfile :around
                #'my/claude-code-ide-tramp--create-lockfile-advice))
  (unless (advice-member-p #'my/claude-code-ide-tramp--create-terminal-session-advice
                           'claude-code-ide--create-terminal-session)
    (advice-add 'claude-code-ide--create-terminal-session :around
                #'my/claude-code-ide-tramp--create-terminal-session-advice))
  (unless (advice-member-p #'my/claude-code-ide-tramp--stop-session-advice
                           'claude-code-ide-mcp--stop-session)
    (advice-add 'claude-code-ide-mcp--stop-session :before
                #'my/claude-code-ide-tramp--stop-session-advice))
  (unless (advice-member-p #'my/claude-code-ide-tramp--cleanup-session-advice
                           'claude-code-ide--cleanup-session)
    (advice-add 'claude-code-ide--cleanup-session :before
                #'my/claude-code-ide-tramp--cleanup-session-advice))
  (unless (advice-member-p #'my/claude-code-ide-tramp--get-config-advice
                           'claude-code-ide-mcp-server-get-config)
    (advice-add 'claude-code-ide-mcp-server-get-config :around
                #'my/claude-code-ide-tramp--get-config-advice))
  (unless (advice-member-p #'my/claude-code-ide-tramp--send-notification-advice
                           'claude-code-ide-mcp--send-notification)
    (advice-add 'claude-code-ide-mcp--send-notification :around
                #'my/claude-code-ide-tramp--send-notification-advice)))

(my/claude-code-ide-tramp-setup)

(provide 'init-claude-code-ide-tramp)
;;; init-claude-code-ide-tramp.el ends here
