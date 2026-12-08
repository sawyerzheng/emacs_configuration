;;; tramp-ssh.el --- TRAMP/SSH path and tunnel utilities -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; 本文件提供本配置内多个模块复用的 TRAMP/SSH 工具：TRAMP 路径解析、
;; SSH target 构造、远程命令路径解析、端口探测，以及 local/remote 两种
;; SSH 端口转发。它不是独立发布包，但也不依赖 grip-mode、claude-code-ide
;; 或其他配置模块；其他 lib/配置可以直接 (require 'tramp-ssh)。
;;
;; 设计要点：
;;
;; 1. 公开的 `tramp-ssh-tunnel' 是每次 `tramp-ssh-open-tunnel' 得到的
;;    handle（lease）。内部共享的 forward 由 refcount 管理；只有最后一个
;;    handle 关闭时才终止 SSH 进程。
;; 2. 每个 forward 使用一个私有 SSH control-master：
;;        ssh -M -S <socket> -N -T ... -L/-R ... <host>
;;    readiness 以 `ssh -S <socket> -O check' 成功且进程存活为准。
;; 3. 转发地址一律显式写 127.0.0.1。不要写成裸端口：OpenSSH 可能在 IPv4
;;    端口被占用时只绑定 IPv6 并仍返回成功。
;; 4. 库只保证 listen 侧转发已建立；target-host:target-port 后的应用是否
;;    就绪由调用方负责。调用方应先启动服务，再打开 tunnel。
;; 5. 非交互认证：默认 BatchMode=yes。需要密码或 host-key 交互的主机不会
;;    在这里弹 prompt；请先通过 ssh/TRAMP 建立可复用认证。
;;
;; 典型用法：
;;
;;   ;; 本地监听 127.0.0.1:8080，转发到远端 127.0.0.1:80
;;   (let ((tunnel (tramp-ssh-open-tunnel "/rpc:host:/project/"
;;                     :direction 'local
;;                     :remote-port 80)))
;;     (unwind-protect
;;         (browse-url (format "http://127.0.0.1:%d/"
;;                             (tramp-ssh-tunnel-local-port tunnel)))
;;       (tramp-ssh-tunnel-close tunnel)))
;;
;;   ;; 远端监听 127.0.0.1:9000，转发到本地 127.0.0.1:9000
;;   (let ((tunnel (tramp-ssh-open-tunnel "/rpc:host:/project/"
;;                     :direction 'remote
;;                     :local-port 9000)))
;;     (unwind-protect
;;         (message "remote port %d ready"
;;                  (tramp-ssh-tunnel-remote-port tunnel))
;;       (tramp-ssh-tunnel-close tunnel)))
;;
;; 共享语义：
;;
;;   - 默认 `:shared nil`，每次 open 新建一个 forward。
;;   - `:shared t` 且 forward key 完全相同（target/direction/hosts/ports）
;;     时复用 live forward，并返回新的 handle；每个 handle 各调用一次
;;     `tramp-ssh-tunnel-close'。
;;   - watch 属于 handle。forward 意外死亡时，所有活跃 handle 的 watch
;;     各触发一次；handle 正常 close 时不触发自己的 watch。
;;
;; 安全边界：
;;
;;   - 默认只允许 127.0.0.1 作为 bind host；非 loopback 需显式设置
;;     `tramp-ssh-allow-non-loopback'，且只接受 IPv4 字面地址。
;;   - control socket 目录必须由当前用户拥有、不可被 group/other 写入；
;;     socket 文件必须是当前用户拥有的 socket，权限不宽于 0600。
;;   - 不执行远程命令；`tramp-ssh-remote-command' 只做路径解析。

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'tramp)

(defgroup tramp-ssh nil
  "TRAMP 路径与 SSH tunnel 工具。"
  :group 'comm
  :prefix "tramp-ssh-")

(defcustom tramp-ssh-program "ssh"
  "本地 ssh 可执行文件。"
  :type 'string
  :group 'tramp-ssh)

(defcustom tramp-ssh-options nil
  "额外的 ssh `-o' 选项列表，例如 (\"ConnectTimeout=10\")。
强制选项（BatchMode、ExitOnForwardFailure、RequestTTY、
ClearAllForwardings、ForwardAgent、ControlMaster、ControlPath、
ControlPersist）不允许出现在这里。"
  :type '(repeat string)
  :group 'tramp-ssh)

(defcustom tramp-ssh-socket-directory (expand-file-name "~/.ssh/emacs-tunnels")
  "SSH control socket 目录。目录必须由当前用户拥有且权限不宽于 0700。"
  :type 'directory
  :group 'tramp-ssh)

(defcustom tramp-ssh-default-timeout 10
  "等待 tunnel readiness 的默认秒数。"
  :type 'number
  :group 'tramp-ssh)

(defcustom tramp-ssh-control-timeout 5
  "单次 `ssh -O' 控制命令的秒数上限。"
  :type 'number
  :group 'tramp-ssh)

(defcustom tramp-ssh-local-port-retries 3
  "自动分配本地端口时，遇到 bind 失败的最大重试次数。"
  :type 'integer
  :group 'tramp-ssh)

(defcustom tramp-ssh-methods '("rpc" "ssh" "scp" "sftp")
  "允许映射到普通 ssh 的 TRAMP method 列表。"
  :type '(repeat string)
  :group 'tramp-ssh)

(defcustom tramp-ssh-allow-non-loopback nil
  "非 nil 时允许使用显式 IPv4 非 loopback 地址作为 bind host。
默认只允许 127.0.0.1；hostname（包括 localhost）始终拒绝，因为可能
解析到多个地址族并造成只绑定部分地址。"
  :type 'boolean
  :group 'tramp-ssh)

(defcustom tramp-ssh-debug nil
  "非 nil 时保留 tunnel 进程 buffer，便于诊断。"
  :type 'boolean
  :group 'tramp-ssh)

;;; Conditions

(define-error 'tramp-ssh-error "TRAMP SSH error")
(define-error 'tramp-ssh-unsupported-path
  "Unsupported TRAMP path" 'user-error)
(define-error 'tramp-ssh-configuration-error
  "TRAMP SSH configuration error" 'user-error)
(define-error 'tramp-ssh-forward-error
  "TRAMP SSH forwarding failed" 'tramp-ssh-error)
(define-error 'tramp-ssh-bind-error
  "TRAMP SSH bind failed" 'tramp-ssh-forward-error)
(define-error 'tramp-ssh-tunnel-timeout
  "TRAMP SSH tunnel timed out" 'tramp-ssh-error)

;;; Small helpers

(defconst tramp-ssh--loopback-host "127.0.0.1")

(defconst tramp-ssh--mandatory-option-keys
  '("batchmode" "exitonforwardfailure" "requesttty"
    "clearallforwardings" "forwardagent" "controlmaster"
    "controlpath" "controlpersist")
  "不允许由 `tramp-ssh-options' 覆盖的 ssh 选项名（小写）。")

(defconst tramp-ssh--mandatory-options
  '("BatchMode=yes"
    "ExitOnForwardFailure=yes"
    "RequestTTY=no"
    "ClearAllForwardings=no"
    "ForwardAgent=no"
    "ControlPersist=no")
  "必须传给 ssh 的选项，用户不可覆盖。")

(defconst tramp-ssh--default-options
  '("ConnectTimeout=5"
    "ServerAliveInterval=30"
    "ServerAliveCountMax=3")
  "可被 `tramp-ssh-options' 覆盖的默认选项。")

(defconst tramp-ssh--local-bind-failure-regexp
  (concat "Address already in use"
          "\\|cannot listen to port"
          "\\|Could not request local forwarding"
          "\\|Port forwarding failed")
  "本地转发输出中表示 listen 侧 bind 失败的片段。")

(defconst tramp-ssh--remote-bind-failure-regexp
  (concat "Address already in use"
          "\\|cannot listen to port"
          "\\|remote port forwarding failed for listen port")
  "远端转发输出中表示 listen 侧 bind 失败的片段。")

(defun tramp-ssh--validated-user-options ()
  "校验并返回 `tramp-ssh-options'。"
  (dolist (option tramp-ssh-options)
    (unless (and (stringp option)
                 (string-match "\\`\\([^=]+\\)=" option))
      (signal 'tramp-ssh-configuration-error
              (list (format "Invalid `tramp-ssh-options' entry: %S"
                            option))))
    (when (member (downcase (match-string 1 option))
                  tramp-ssh--mandatory-option-keys)
      (signal 'tramp-ssh-configuration-error
              (list (format "Option %S cannot be overridden"
                            (match-string 1 option))))))
  tramp-ssh-options)

(defun tramp-ssh--validated-program ()
  "校验并返回 `tramp-ssh-program'。"
  (unless (and (stringp tramp-ssh-program)
               (not (string-empty-p tramp-ssh-program)))
    (signal 'tramp-ssh-configuration-error
            (list "`tramp-ssh-program' must be a non-empty string")))
  tramp-ssh-program)

(defun tramp-ssh--unique-process-name (prefix)
  "返回一个未被占用的、以 PREFIX 开头的进程名。"
  (let ((index 0) name)
    (while (get-process
            (setq name (format "%s-%d" prefix (setq index (1+ index))))))
    name))

(defun tramp-ssh--buffer-output (buffer)
  "返回 BUFFER 的字符串内容，忽略已死亡的 buffer。"
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (string-trim (buffer-substring-no-properties (point-min) (point-max))))))

(defun tramp-ssh--validate-component (value label)
  "校验 ssh 目标组件 VALUE；LABEL 用于错误信息。"
  (when (and value
             (string-match-p "\\`-\\|[[:cntrl:][:space:]]" value))
    (signal 'tramp-ssh-configuration-error
            (list (format "%s contains an unsafe character: %S" label value))))
  value)

(defun tramp-ssh--normalize-port (port)
  "把 TRAMP 的 PORT 规范化为 1..65535 的数字字符串，或 nil。"
  (when port
    (let ((text (format "%s" port)))
      (unless (string-match-p "\\`[0-9]+\\'" text)
        (signal 'tramp-ssh-configuration-error
                (list (format "Invalid port: %S" port))))
      (let ((number (string-to-number text)))
        (unless (<= 1 number 65535)
          (signal 'tramp-ssh-configuration-error
                  (list (format "Port out of range: %S" port))))
        (number-to-string number)))))

(defun tramp-ssh--validate-forward-port (port label)
  "校验并返回转发端口 PORT；LABEL 用于错误信息。"
  (let ((number (cond ((integerp port) port)
                      ((and (stringp port)
                            (string-match-p "\\`[0-9]+\\'" port))
                       (string-to-number port))
                      (t
                       (signal 'tramp-ssh-configuration-error
                               (list (format "%s must be an integer: %S"
                                             label port)))))))
    (unless (<= 1 number 65535)
      (signal 'tramp-ssh-configuration-error
              (list (format "%s out of range: %S" label port))))
    number))

(defun tramp-ssh--ipv4-literal-p (host)
  "判断 HOST 是否是 IPv4 字面地址。"
  (and (stringp host)
       (string-match-p "\\`\\(?:[0-9]\\{1,3\\}\\.\\)\\{3\\}[0-9]\\{1,3\\}\\'"
                       host)
       (cl-every (lambda (part)
                   (<= (string-to-number part) 255))
                 (split-string host "\\."))))

(defun tramp-ssh--validate-bind-host (host label)
  "校验转发 bind 地址 HOST；LABEL 用于错误信息。"
  (cond
   ((equal host tramp-ssh--loopback-host) host)
   ((and tramp-ssh-allow-non-loopback
         (tramp-ssh--ipv4-literal-p host))
    host)
   (t
    (signal 'tramp-ssh-configuration-error
            (list (format "%s must be the literal IPv4 address %s%s: %S"
                          label tramp-ssh--loopback-host
                          (if tramp-ssh-allow-non-loopback
                              " or an explicit non-loopback IPv4 literal"
                            "")
                          host))))))

;;; TRAMP target and path helpers

(cl-defstruct (tramp-ssh-target
               (:constructor tramp-ssh--make-target)
               (:copier nil))
  method host user port hop prefix)

(defun tramp-ssh-target-from-path (path)
  "从 TRAMP PATH 构造 `tramp-ssh-target'。
不支持的 method、multi-hop、缺失 host、非法 user/port 会 signal。"
  (let* ((vec (condition-case err
                  (tramp-dissect-file-name path)
                (error
                 (signal 'tramp-ssh-unsupported-path
                         (list (format "Cannot parse TRAMP path %S: %s"
                                       path (error-message-string err)))))))
         (method (tramp-file-name-method vec))
         (host (tramp-file-name-host vec))
         (user (tramp-file-name-user vec))
         (port (tramp-ssh--normalize-port (tramp-file-name-port vec)))
         (hop (tramp-file-name-hop vec))
         (prefix (file-remote-p path)))
    (unless (member method tramp-ssh-methods)
      (signal 'tramp-ssh-unsupported-path
              (list (format "TRAMP method %S is not SSH-reachable" method))))
    (when hop
      (signal 'tramp-ssh-unsupported-path
              (list (format "Multi-hop TRAMP paths are not supported: %S"
                            path))))
    (unless (and host (not (string-empty-p host)))
      (signal 'tramp-ssh-unsupported-path
              (list (format "TRAMP host is missing: %S" path))))
    (unless prefix
      (signal 'tramp-ssh-unsupported-path
              (list (format "Not a remote path: %S" path))))
    (tramp-ssh--make-target
     :method method
     :host (tramp-ssh--validate-component host "Host")
     :user (when (and user (not (string-empty-p user)))
             (tramp-ssh--validate-component user "User"))
     :port port
     :hop nil
     :prefix prefix)))

(defun tramp-ssh-target-key (target)
  "返回 TARGET 的稳定 key。"
  (list (tramp-ssh-target-method target)
        (tramp-ssh-target-host target)
        (tramp-ssh-target-user target)
        (tramp-ssh-target-port target)
        (tramp-ssh-target-hop target)))

(defun tramp-ssh-target-description (target)
  "返回 TARGET 的可读描述。"
  (format "%s@%s%s"
          (or (tramp-ssh-target-user target) "default-user")
          (tramp-ssh-target-host target)
          (if (tramp-ssh-target-port target)
              (format "#%s" (tramp-ssh-target-port target))
            "")))

(defun tramp-ssh-target-ssh-args (target)
  "返回 TARGET 的 `-l'/`-p' 参数列表。"
  (append (when (tramp-ssh-target-user target)
            (list "-l" (tramp-ssh-target-user target)))
          (when (tramp-ssh-target-port target)
            (list "-p" (tramp-ssh-target-port target)))))

(defun tramp-ssh-remote-p (path)
  "PATH 是否访问远程文件。"
  (and path (file-remote-p path)))

(defun tramp-ssh-remote-prefix (path)
  "返回 PATH 的 TRAMP 前缀（如 \"/rpc:host:\"），或 nil。"
  (and path (file-remote-p path)))

(defun tramp-ssh-localname (path)
  "返回 PATH 在远端侧的 plain 路径；本地 PATH 原样返回。"
  (or (file-remote-p path 'localname) path))

(defun tramp-ssh-remote-name (path plain)
  "把 PLAIN 远端路径加上 PATH 的 TRAMP 前缀。"
  (let ((prefix (tramp-ssh-remote-prefix path)))
    (if prefix (concat prefix plain) plain)))

(defun tramp-ssh-remote-home (path)
  "返回 PATH 对应远端主机的 plain home 目录。
该操作可能建立 TRAMP 连接。"
  (let* ((vec (condition-case err
                  (tramp-dissect-file-name path)
                (error
                 (signal 'tramp-ssh-unsupported-path
                         (list (format "Cannot parse TRAMP path %S: %s"
                                       path (error-message-string err)))))))
         (home (or (tramp-get-connection-property vec "~" nil)
                   (tramp-get-connection-property vec "home-directory" nil))))
    (unless (and home (not (string-empty-p home)))
      (signal 'tramp-ssh-error
              (list (format "Cannot determine remote home for %S" path))))
    (directory-file-name home)))

(defun tramp-ssh-remote-command (path command)
  "把 COMMAND 解析成可在远端 PATH 上执行的程序路径。
`~' 开头的路径在远端展开；绝对路径原样返回；bare command 原样返回。
本函数不执行命令，可能因 `~' 展开触发 TRAMP 连接。"
  (unless (and command (not (string-empty-p command)))
    (signal 'tramp-ssh-configuration-error
            (list "Remote command must not be empty")))
  (let ((prefix (tramp-ssh-remote-prefix path)))
    (cond
     ((string-prefix-p "~" command)
      (unless prefix
        (signal 'tramp-ssh-unsupported-path
                (list (format "Not a remote path: %S" path))))
      (file-local-name (expand-file-name (concat prefix command))))
     ((file-name-absolute-p command) command)
     (t command))))

(defun tramp-ssh-remote-command-file (path command)
  "返回 COMMAND 对应的 TRAMP 文件路径；bare command 返回 nil。"
  (unless (and command (not (string-empty-p command)))
    (signal 'tramp-ssh-configuration-error
            (list "Remote command must not be empty")))
  (let ((prefix (tramp-ssh-remote-prefix path)))
    (cond
     ((string-prefix-p "~" command)
      (unless prefix
        (signal 'tramp-ssh-unsupported-path
                (list (format "Not a remote path: %S" path))))
      (expand-file-name (concat prefix command)))
     ((file-name-absolute-p command)
      (if prefix (concat prefix command) command))
     (t nil))))

(defun tramp-ssh-remote-command-executable-p (path command)
  "判断 COMMAND 在远端 PATH 是否可执行。
bare command 假定可由远端 PATH 解析，返回 t；其余情况可能触发远端 stat。"
  (let ((file (tramp-ssh-remote-command-file path command)))
    (or (null file) (file-executable-p file))))

;;; Port helpers

(defun tramp-ssh-find-free-local-port ()
  "返回一个当前空闲的本地 127.0.0.1 TCP 端口。
该端口只是候选，不构成预留；真正 bind 结果由 ssh 决定。"
  (let ((probe (make-network-process
                :name (tramp-ssh--unique-process-name "tramp-ssh-port-probe")
                :server t
                :host tramp-ssh--loopback-host
                :service 0
                :family 'ipv4
                :noquery t)))
    (unwind-protect
        (process-contact probe :service)
      (delete-process probe))))

(defun tramp-ssh-wait-port (host port timeout &optional process)
  "等待 HOST:PORT 接受 TCP 连接，最多 TIMEOUT 秒。
PROCESS 非 nil 且死亡时提前返回 nil。只用于诊断，不作为 tunnel 就绪条件。"
  (let ((deadline (+ (float-time) timeout))
        ok)
    (while (and (not ok)
                (< (float-time) deadline)
                (or (null process) (process-live-p process)))
      (condition-case nil
          (let ((probe (open-network-stream
                        (tramp-ssh--unique-process-name "tramp-ssh-port-wait")
                        nil host port)))
            (delete-process probe)
            (setq ok t))
        (error
         (accept-process-output process 0.1))))
    ok))

;;; Socket directory and control commands

(defun tramp-ssh--ensure-socket-directory ()
  "确保并返回安全的 control socket 目录。"
  (let* ((dir (expand-file-name tramp-ssh-socket-directory))
         (attrs (file-attributes dir)))
    (when (and (tramp-ssh-remote-p dir))
      (signal 'tramp-ssh-configuration-error
              (list "`tramp-ssh-socket-directory' must be local")))
    (unless attrs
      (make-directory dir t)
      (set-file-modes dir #o700)
      (setq attrs (file-attributes dir)))
    (unless (and (file-directory-p dir)
                 (not (file-symlink-p dir))
                 (= (file-attribute-user-id attrs) (user-uid))
                 (zerop (logand (file-modes dir) #o077)))
      (signal 'tramp-ssh-configuration-error
              (list (format
                     "Unsafe control socket directory %S: \
must be a real directory owned by uid %s with mode 0700"
                     dir (user-uid)))))
    dir))

(defun tramp-ssh--make-socket-path (dir)
  "在 DIR 中生成一个随机的 control socket 文件名。"
  (make-temp-name (expand-file-name (format "tramp-ssh-%d-" (emacs-pid)) dir)))

(defun tramp-ssh--verify-socket (socket target)
  "校验 SOCKET 是当前用户拥有的私有 socket；否则 signal。"
  (let ((attrs (file-attributes socket)))
    (unless (and attrs
                 (not (file-symlink-p socket))
                 (= (file-attribute-user-id attrs) (user-uid))
                 (let ((modes (file-attribute-modes attrs)))
                   (and (string-prefix-p "s" modes)
                        (zerop (logand (file-modes socket) #o077)))))
      (signal 'tramp-ssh-configuration-error
              (list (format "Unsafe control socket %S for %s"
                            socket (tramp-ssh-target-description target)))))))

(defun tramp-ssh--control-command (socket target operation &rest extra-args)
  "执行 ssh -S SOCKET -O OPERATION [EXTRA-ARGS] TARGET，返回 (STATUS . OUTPUT)。
STATUS 为整数或 `timeout'。"
  (let* ((program (tramp-ssh--validated-program))
         (buffer (generate-new-buffer " *tramp-ssh-control*"))
         (command (append
                   (list program "-S" socket "-O" operation)
                   (tramp-ssh-target-ssh-args target)
                   extra-args
                   (list (tramp-ssh-target-host target))))
         process status)
    (unwind-protect
        (condition-case err
            (progn
              (setq process
                    (let ((default-directory temporary-file-directory))
                      (make-process
                       :name (tramp-ssh--unique-process-name "tramp-ssh-control")
                       :buffer buffer
                       :command command
                       :connection-type 'pipe
                       :noquery t)))
              (let ((deadline (+ (float-time) tramp-ssh-control-timeout)))
                (while (and (process-live-p process)
                            (< (float-time) deadline))
                  (accept-process-output process 0.05)))
              (setq status
                    (if (process-live-p process)
                        (progn
                          (delete-process process)
                          'timeout)
                      (let ((exit (process-exit-status process)))
                        (cond ((integerp exit) exit)
                              ((and (stringp exit)
                                    (string-match-p "\\`[0-9]+\\'" exit))
                               (string-to-number exit))
                              (t 1)))))
              (cons status (tramp-ssh--buffer-output buffer)))
          (error
           (signal 'tramp-ssh-error
                   (list (format "Cannot run %s -O %s for %s: %s"
                                 program operation
                                 (tramp-ssh-target-description target)
                                 (error-message-string err))))))
      (when (and process (process-live-p process))
        (delete-process process))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

;;; Forward internals

(cl-defstruct (tramp-ssh--forward
               (:constructor tramp-ssh--make-forward)
               (:copier nil))
  key target direction local-host local-port remote-host remote-port
  process buffer socket state refcount handles closing-p created-at)

(cl-defstruct (tramp-ssh-tunnel
               (:constructor tramp-ssh--make-tunnel)
               (:copier nil))
  id forward watches closed-p)

(defvar tramp-ssh--forwards (make-hash-table :test #'equal)
  "key -> `tramp-ssh--forward'。")

(defvar tramp-ssh--forward-list nil
  "所有 active `tramp-ssh--forward'。")

(defun tramp-ssh--make-forward-key (target direction
                                      local-host local-port
                                      remote-host remote-port)
  "构造 forward key。"
  (list (tramp-ssh-target-key target)
        direction local-host local-port remote-host remote-port))

(defun tramp-ssh--key-of (forward)
  "返回 FORWARD 的 key。"
  (tramp-ssh--make-forward-key
   (tramp-ssh--forward-target forward)
   (tramp-ssh--forward-direction forward)
   (tramp-ssh--forward-local-host forward)
   (tramp-ssh--forward-local-port forward)
   (tramp-ssh--forward-remote-host forward)
   (tramp-ssh--forward-remote-port forward)))

(defun tramp-ssh--register-forward (forward)
  "登记 FORWARD。"
  (puthash (tramp-ssh--key-of forward) forward tramp-ssh--forwards)
  (push forward tramp-ssh--forward-list))

(defun tramp-ssh--unregister-forward (forward)
  "从 registry 中移除 FORWARD。"
  (let ((key (ignore-errors (tramp-ssh--key-of forward))))
    (when (and key (eq (gethash key tramp-ssh--forwards) forward))
      (remhash key tramp-ssh--forwards)))
  (setq tramp-ssh--forward-list (delq forward tramp-ssh--forward-list)))

(defun tramp-ssh--forward-live-p (forward)
  "FORWARD 是否处于 ready 且进程存活。"
  (and forward
       (eq (tramp-ssh--forward-state forward) 'ready)
       (process-live-p (tramp-ssh--forward-process forward))))

(defun tramp-ssh-tunnel-live-p (tunnel)
  "TUNNEL handle 是否仍可用。"
  (and tunnel
       (not (tramp-ssh-tunnel-closed-p tunnel))
       (tramp-ssh--forward-live-p (tramp-ssh-tunnel-forward tunnel))))

(defun tramp-ssh-tunnel-output (tunnel)
  "返回 TUNNEL 对应 SSH 进程的输出，或 nil。"
  (when tunnel
    (tramp-ssh--buffer-output
     (tramp-ssh--forward-buffer (tramp-ssh-tunnel-forward tunnel)))))

;; 公开命名明确地暴露 local/remote 端口。
(defun tramp-ssh-tunnel-local-port (tunnel)
  "返回 TUNNEL 的本地端口。"
  (tramp-ssh--forward-local-port (tramp-ssh-tunnel-forward tunnel)))

(defun tramp-ssh-tunnel-remote-port (tunnel)
  "返回 TUNNEL 的远端端口。"
  (tramp-ssh--forward-remote-port (tramp-ssh-tunnel-forward tunnel)))

(defun tramp-ssh-tunnel-add-watch (tunnel function)
  "给 TUNNEL 添加异常死亡 watch FUNCTION。
FUNCTION 以 (FUNCTION TUNNEL EVENT) 调用；正常 close 不触发。"
  (when (tramp-ssh-tunnel-closed-p tunnel)
    (signal 'tramp-ssh-configuration-error
            (list "Cannot add a watch to a closed tunnel")))
  (cl-pushnew function (tramp-ssh-tunnel-watches tunnel) :test #'eq)
  function)

(defun tramp-ssh-tunnel-remove-watch (tunnel function)
  "从 TUNNEL 移除 watch FUNCTION。"
  (setf (tramp-ssh-tunnel-watches tunnel)
        (delq function (tramp-ssh-tunnel-watches tunnel))))

;;; Forward start and lifecycle

(defun tramp-ssh--forward-bind-failure-p (direction output)
  "判断 DIRECTION 的转发失败 OUTPUT 是否是 listen 侧 bind 失败。"
  (and output
       (let ((case-fold-search t)
             (regexp (pcase direction
                       ('local tramp-ssh--local-bind-failure-regexp)
                       ('remote tramp-ssh--remote-bind-failure-regexp)
                       (_ nil))))
         (and regexp (string-match-p regexp output)))))

(defun tramp-ssh--run-remote-command (socket target command)
  "Run COMMAND on TARGET through the master at SOCKET.
Return (STATUS . OUTPUT); STATUS is an integer or `timeout'."
  (let* ((program (tramp-ssh--validated-program))
         (buffer (generate-new-buffer " *tramp-ssh-command*"))
         (argv (append
                (list program "-S" socket "-o" "BatchMode=yes" "-T")
                (tramp-ssh-target-ssh-args target)
                (list (tramp-ssh-target-host target) command)))
         process status)
    (unwind-protect
        (condition-case err
            (progn
              (setq process
                    (let ((default-directory temporary-file-directory))
                      (make-process
                       :name (tramp-ssh--unique-process-name
                              "tramp-ssh-command")
                       :buffer buffer
                       :command argv
                       :connection-type 'pipe
                       :noquery t)))
              (let ((deadline (+ (float-time) tramp-ssh-control-timeout)))
                (while (and (process-live-p process)
                            (< (float-time) deadline))
                  (accept-process-output process 0.05)))
              (setq status
                    (if (process-live-p process)
                        (progn
                          (delete-process process)
                          'timeout)
                      (process-exit-status process)))
              (cons status (tramp-ssh--buffer-output buffer)))
          (error
           (signal 'tramp-ssh-error
                   (list (format "Cannot run remote command for %s: %s"
                                 (tramp-ssh-target-description target)
                                 (error-message-string err))))))
      (when (and process (process-live-p process))
        (delete-process process))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun tramp-ssh--remote-probe-script (remote-port)
  "Return a shell probe for a remote IPv4 listener on REMOTE-PORT."
  (format
   (concat
    "if command -v ss >/dev/null 2>&1; then "
    "ss -ltn 2>/dev/null | grep -q '127.0.0.1:%d ' && exit 0; "
    "fi; "
    "if command -v netstat >/dev/null 2>&1; then "
    "netstat -ltn 2>/dev/null | grep -q '127.0.0.1:%d ' && exit 0; "
    "fi; "
    "if command -v python3 >/dev/null 2>&1; then "
    "python3 -c 'import socket,sys; s=socket.socket(); s.settimeout(1); "
    "sys.exit(0 if s.connect_ex((\"127.0.0.1\",%d))==0 else 1)'; "
    "exit $?; "
    "fi; "
    "exit 2")
   remote-port remote-port remote-port))

(defun tramp-ssh--remote-listener-ready-p (socket target remote-port)
  "Return `ready', `not-ready', `unverifiable', or `timeout' for REMOTE-PORT."
  (let* ((result (tramp-ssh--run-remote-command
                  socket target
                  (tramp-ssh--remote-probe-script remote-port)))
         (status (car result))
         (code (cond ((integerp status) status)
                     ((and (stringp status)
                           (string-match-p "\\`[0-9]+\\'" status))
                      (string-to-number status))
                     (t nil))))
    (cond
     ((and code (zerop code)) 'ready)
     ((eq status 'timeout) 'timeout)
     ((eql code 2) 'unverifiable)
     (t 'not-ready))))

(defun tramp-ssh--delete-socket (socket)
  "删除 SOCKET 文件，忽略错误。"
  (when (and socket (file-exists-p socket))
    (ignore-errors (delete-file socket))))

(defun tramp-ssh--abort-master (forward)
  "Best-effort exit FORWARD's SSH master, then delete its process/socket.
Return non-nil when the process is no longer live."
  (let* ((process (tramp-ssh--forward-process forward))
         (socket (tramp-ssh--forward-socket forward))
         (target (tramp-ssh--forward-target forward)))
    (when (process-live-p process)
      (ignore-errors
        (tramp-ssh--control-command socket target "exit"))
      (let ((deadline (+ (float-time) 1)))
        (while (and (process-live-p process)
                    (< (float-time) deadline))
          (accept-process-output process 0.05)))
      (when (process-live-p process)
        (ignore-errors (delete-process process))))
    (tramp-ssh--delete-socket socket)
    (not (process-live-p process))))

(defun tramp-ssh--cleanup-forward (forward)
  "释放 FORWARD 的进程、socket 和 buffer。"
  (let ((process (tramp-ssh--forward-process forward))
        (buffer (tramp-ssh--forward-buffer forward))
        (socket (tramp-ssh--forward-socket forward)))
    (when (process-live-p process)
      (ignore-errors (delete-process process)))
    (tramp-ssh--delete-socket socket)
    (unless tramp-ssh-debug
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun tramp-ssh--forward-died (forward event)
  "处理处于 ready 状态的 FORWARD 意外死亡。"
  (setf (tramp-ssh--forward-state forward) 'failed
        (tramp-ssh--forward-closing-p forward) t)
  (tramp-ssh--unregister-forward forward)
  (let ((handles (copy-sequence (tramp-ssh--forward-handles forward))))
    (dolist (handle handles)
      (unless (tramp-ssh-tunnel-closed-p handle)
        (dolist (watch (copy-sequence (tramp-ssh-tunnel-watches handle)))
          (condition-case err
              (funcall watch handle event)
            (error
             (message "tramp-ssh: watch error for %s: %s"
                      (tramp-ssh-target-description
                       (tramp-ssh--forward-target forward))
                      (error-message-string err))))))))
  (tramp-ssh--cleanup-forward forward))

(defun tramp-ssh--sentinel (process event)
  "PROCESS 的 sentinel。"
  (when (memq (process-status process) '(exit signal))
    (when-let* ((forward (process-get process 'tramp-ssh--forward)))
      (cond
       ((memq (tramp-ssh--forward-state forward) '(closing closed))
        (tramp-ssh--cleanup-forward forward))
       (t
        (tramp-ssh--forward-died forward event))))))

(defun tramp-ssh--forward-arguments (direction
                                     local-host local-port
                                     remote-host remote-port)
  "返回 ssh 的 `-L'/`-R' 参数列表。"
  (pcase direction
    ('local
     (list "-L" (format "%s:%d:%s:%d"
                        local-host local-port remote-host remote-port)))
    ('remote
     (list "-R" (format "%s:%d:%s:%d"
                        remote-host remote-port local-host local-port)))
    (_
     (signal 'tramp-ssh-configuration-error
             (list (format "Invalid direction: %S" direction))))))

(defun tramp-ssh--ssh-command (program user-options target socket)
  "构造 control-master 的 ssh 命令；不含 forward 参数。
forward 后续通过 `ssh -O forward' 同步添加。"
  (append
   (list program "-M" "-S" socket "-N" "-T")
   (mapcan (lambda (option) (list "-o" option))
           tramp-ssh--mandatory-options)
   (mapcan (lambda (option) (list "-o" option))
           user-options)
   (mapcan (lambda (option) (list "-o" option))
           tramp-ssh--default-options)
   (tramp-ssh-target-ssh-args target)
   (list (tramp-ssh-target-host target))))

(defun tramp-ssh--start-failure (forward _process output)
  "清理并 signal master 启动失败。OUTPUT 是 SSH 输出。
master 启动阶段还没有添加 forward，因此这里的失败不是 bind 失败。"
  (let ((aborted (tramp-ssh--abort-master forward)))
    (unless tramp-ssh-debug
      (let ((buffer (tramp-ssh--forward-buffer forward)))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))
    (signal 'tramp-ssh-forward-error
            (list (format "SSH master failed for %s%s%s"
                          (tramp-ssh-target-description
                           (tramp-ssh--forward-target forward))
                          (if output (format ": %s" output) "")
                          (if aborted
                              ""
                            "; master cleanup did not complete"))))))

(cl-defun tramp-ssh--start-forward (target direction
                                           local-host local-port
                                           remote-host remote-port
                                           timeout name-prefix)
  "启动一个 SSH control-master forward 并等待 readiness。
返回 `tramp-ssh--forward'；失败 signal `tramp-ssh-bind-error'、
`tramp-ssh-forward-error' 或 `tramp-ssh-tunnel-timeout'。"
  (let* ((program (tramp-ssh--validated-program))
         (user-options (tramp-ssh--validated-user-options))
         (dir (tramp-ssh--ensure-socket-directory))
         (socket (tramp-ssh--make-socket-path dir))
         (forward (tramp-ssh--make-forward
                   :target target
                   :direction direction
                   :local-host local-host
                   :local-port local-port
                   :remote-host remote-host
                   :remote-port remote-port
                   :socket socket
                   :state 'starting
                   :refcount 0
                   :handles nil
                   :closing-p nil
                   :created-at (float-time)))
         (buffer (generate-new-buffer
                  (format " *%s %s*" (or name-prefix "tramp-ssh")
                          (tramp-ssh-target-description target))))
         (forward-arg (tramp-ssh--forward-arguments
                       direction local-host local-port
                       remote-host remote-port))
         (command (tramp-ssh--ssh-command
                   program user-options target socket))
         (deadline (+ (float-time) timeout))
         (master-ready nil)
         process)
    (setf (tramp-ssh--forward-buffer forward) buffer)
    (condition-case err
        (progn
          (setq process
                (let ((default-directory temporary-file-directory))
                  (make-process
                   :name (tramp-ssh--unique-process-name "tramp-ssh")
                   :buffer buffer
                   :command command
                   :connection-type 'pipe
                   :noquery t)))
          (setf (tramp-ssh--forward-process forward) process)
          ;; 先等 master 本身就绪；forward 通过同步的 `-O forward' 添加，
          ;; 避免 control socket 先出现、forward 稍后才失败的 readiness 竞态。
          (while (and (not master-ready) (< (float-time) deadline))
            (if (not (process-live-p process))
                (setq deadline 0)
              (let ((result (tramp-ssh--control-command
                             socket target "check")))
                (if (and (integerp (car result)) (zerop (car result)))
                    (setq master-ready t)
                  (accept-process-output process 0.1)))))
          (cond
           ((not (process-live-p process))
            (tramp-ssh--start-failure
             forward process (tramp-ssh--buffer-output buffer)))
           ((not master-ready)
            (let ((output (tramp-ssh--buffer-output buffer))
                  (aborted (tramp-ssh--abort-master forward)))
              (unless tramp-ssh-debug
                (when (buffer-live-p buffer) (kill-buffer buffer)))
              (signal 'tramp-ssh-tunnel-timeout
                      (list (format "SSH tunnel timeout for %s%s%s"
                                    (tramp-ssh-target-description target)
                                    (if output (format ": %s" output) "")
                                    (if aborted
                                        ""
                                      "; master cleanup did not complete"))))))
           (t
            (let* ((result (apply #'tramp-ssh--control-command
                                  socket target "forward" forward-arg))
                   (status (car result))
                   (forward-output (cdr result))
                   (master-output (tramp-ssh--buffer-output buffer))
                   (combined-output
                    (string-join
                     (delq nil
                           (list (unless (string-empty-p (or forward-output ""))
                                   forward-output)
                                 (unless (string-empty-p (or master-output ""))
                                   master-output)))
                     "\n")))
              (unless (and (integerp status) (zerop status))
                (let ((bind-failure
                       (and (process-live-p process)
                            (tramp-ssh--forward-bind-failure-p
                             direction combined-output)))
                      (aborted (tramp-ssh--abort-master forward)))
                  (unless tramp-ssh-debug
                    (when (buffer-live-p buffer) (kill-buffer buffer)))
                  (signal (if bind-failure
                              'tramp-ssh-bind-error
                            'tramp-ssh-forward-error)
                          (list (format "SSH forward failed for %s (status %S)%s%s"
                                        (tramp-ssh-target-description target)
                                        status
                                        (if (and combined-output
                                                 (not (string-empty-p combined-output)))
                                            (format ": %s" combined-output)
                                          "")
                                        (if aborted
                                            ""
                                          "; master cleanup did not complete")))))))
            (when (eq direction 'remote)
              (let ((probe (tramp-ssh--remote-listener-ready-p
                            socket target remote-port)))
                (unless (eq probe 'ready)
                  (let ((aborted (tramp-ssh--abort-master forward)))
                    (unless tramp-ssh-debug
                      (when (buffer-live-p buffer) (kill-buffer buffer)))
                    (signal 'tramp-ssh-forward-error
                            (list (format
                                   "Remote listener %s:%d is %s%s"
                                   remote-host remote-port probe
                                   (if aborted
                                       ""
                                     "; master cleanup did not complete"))))))))
            (tramp-ssh--verify-socket socket target)
            (unless (process-live-p process)
              (tramp-ssh--start-failure
               forward process (tramp-ssh--buffer-output buffer)))
            (process-put process 'tramp-ssh--forward forward)
            (set-process-sentinel process #'tramp-ssh--sentinel)
            (unless (process-live-p process)
              (tramp-ssh--start-failure
               forward process (tramp-ssh--buffer-output buffer)))
            (setf (tramp-ssh--forward-state forward) 'ready)
            forward)))
      ((error quit)
       (ignore-errors (tramp-ssh--abort-master forward))
       (unless tramp-ssh-debug
         (when (buffer-live-p buffer) (kill-buffer buffer)))
       (signal (car err) (cdr err))))))

(defun tramp-ssh--make-handle (forward)
  "为 FORWARD 创建一个新的公开 handle。"
  (let ((handle (tramp-ssh--make-tunnel
                 :id (gensym "tramp-ssh-tunnel-")
                 :forward forward
                 :watches nil
                 :closed-p nil)))
    (setf (tramp-ssh--forward-handles forward)
          (cons handle (tramp-ssh--forward-handles forward))
          (tramp-ssh--forward-refcount forward)
          (1+ (tramp-ssh--forward-refcount forward)))
    handle))

;;; Public open/close

;;;###autoload
(cl-defun tramp-ssh-open-tunnel (path-or-target
                                 &key direction
                                 (local-host tramp-ssh--loopback-host)
                                 local-port
                                 (remote-host tramp-ssh--loopback-host)
                                 remote-port
                                 timeout
                                 shared
                                 (name-prefix "tramp-ssh"))
  "打开一个 SSH 端口转发，返回 `tramp-ssh-tunnel' handle。

PATH-OR-TARGET 是 TRAMP 路径或 `tramp-ssh-target'。
DIRECTION 为 `local'（本地监听，连接远端）或 `remote'（远端监听，
连接本地）。
LOCAL-PORT 为 nil 时自动分配本地候选端口（仅 `local' direction）。
REMOTE-PORT 在 `remote' direction 下默认等于 LOCAL-PORT。
SHARED 非 nil 时，相同 forward 的 live tunnel 会被复用并增加 refcount。

调用方必须对每次成功 open 的 handle 调用一次
`tramp-ssh-tunnel-close'。"
  (let* ((target (if (tramp-ssh-target-p path-or-target)
                     path-or-target
                   (tramp-ssh-target-from-path path-or-target)))
         (direction (or direction 'local))
         (timeout (or timeout tramp-ssh-default-timeout)))
    (unless (memq direction '(local remote))
      (signal 'tramp-ssh-configuration-error
              (list (format "Invalid direction: %S" direction))))
    (unless (and (numberp timeout) (> timeout 0))
      (signal 'tramp-ssh-configuration-error
              (list (format "Timeout must be positive: %S" timeout))))
    (setq local-host (tramp-ssh--validate-bind-host local-host "Local host"))
    (setq remote-host (tramp-ssh--validate-bind-host remote-host "Remote host"))
    (pcase direction
      ('local
       (unless remote-port
         (signal 'tramp-ssh-configuration-error
                 (list "`:remote-port' is required for a local forward")))
       (setq remote-port (tramp-ssh--validate-forward-port
                          remote-port "Remote port"))
       (when local-port
         (setq local-port (tramp-ssh--validate-forward-port
                           local-port "Local port"))))
      ('remote
       (unless local-port
         (signal 'tramp-ssh-configuration-error
                 (list "`:local-port' is required for a remote forward")))
       (setq local-port (tramp-ssh--validate-forward-port
                         local-port "Local port"))
       (setq remote-port (tramp-ssh--validate-forward-port
                          (or remote-port local-port) "Remote port"))))
    ;; 固定端口且共享时，先复用 live forward。
    (when (and shared local-port)
      (let* ((key (tramp-ssh--make-forward-key target direction
                                          local-host local-port
                                          remote-host remote-port))
             (existing (gethash key tramp-ssh--forwards)))
        (when existing
          (if (tramp-ssh--forward-live-p existing)
              (cl-return-from tramp-ssh-open-tunnel
                (tramp-ssh--make-handle existing))
            (tramp-ssh--close-forward existing)))))
    (let ((max-attempts (if local-port 0 tramp-ssh-local-port-retries))
          (attempt 0))
      (catch 'tramp-ssh-open-done
        (while (<= attempt max-attempts)
          (let ((candidate (or local-port (tramp-ssh-find-free-local-port))))
            (condition-case err
                (let ((forward (tramp-ssh--start-forward
                                target direction
                                local-host candidate
                                remote-host remote-port
                                timeout name-prefix)))
                  (tramp-ssh--register-forward forward)
                  (throw 'tramp-ssh-open-done
                         (tramp-ssh--make-handle forward)))
              (tramp-ssh-bind-error
               (if (< attempt max-attempts)
                   (setq attempt (1+ attempt))
                 (signal (car err) (cdr err)))))))))))

(defun tramp-ssh--close-forward (forward)
  "关闭 FORWARD：unregister、终止进程、删除 socket/buffer。"
  (unless (memq (tramp-ssh--forward-state forward) '(closing closed))
    (let ((state (tramp-ssh--forward-state forward)))
      (setf (tramp-ssh--forward-state forward) 'closing
            (tramp-ssh--forward-closing-p forward) t)
      (tramp-ssh--unregister-forward forward)
      (when (eq state 'ready)
        (let ((process (tramp-ssh--forward-process forward)))
          (when (process-live-p process)
            (ignore-errors
              (tramp-ssh--control-command
               (tramp-ssh--forward-socket forward)
               (tramp-ssh--forward-target forward)
               "exit")))))
      (setf (tramp-ssh--forward-state forward) 'closed)
      (tramp-ssh--cleanup-forward forward))))

(defun tramp-ssh-tunnel-close (tunnel)
  "关闭 TUNNEL handle。幂等；只有最后一个 handle 会终止 SSH 进程。"
  (unless (tramp-ssh-tunnel-closed-p tunnel)
    (setf (tramp-ssh-tunnel-watches tunnel) nil
          (tramp-ssh-tunnel-closed-p tunnel) t)
    (let* ((forward (tramp-ssh-tunnel-forward tunnel))
           (handles (delq tunnel (tramp-ssh--forward-handles forward)))
           (refcount (1- (tramp-ssh--forward-refcount forward))))
      (setf (tramp-ssh--forward-handles forward) handles
            (tramp-ssh--forward-refcount forward) refcount)
      (when (<= refcount 0)
        (tramp-ssh--close-forward forward)))))

(defun tramp-ssh-close-all-tunnels ()
  "强制关闭所有 tunnel。用于 `kill-emacs-hook'，不等待 refcount。"
  (dolist (forward (copy-sequence tramp-ssh--forward-list))
    (dolist (handle (copy-sequence (tramp-ssh--forward-handles forward)))
      (setf (tramp-ssh-tunnel-watches handle) nil
            (tramp-ssh-tunnel-closed-p handle) t))
    (setf (tramp-ssh--forward-state forward) 'closing
          (tramp-ssh--forward-closing-p forward) t
          (tramp-ssh--forward-handles forward) nil
          (tramp-ssh--forward-refcount forward) 0)
    (tramp-ssh--unregister-forward forward)
    (tramp-ssh--cleanup-forward forward))
  (clrhash tramp-ssh--forwards)
  (setq tramp-ssh--forward-list nil))

(add-hook 'kill-emacs-hook #'tramp-ssh-close-all-tunnels)

(provide 'tramp-ssh)
;;; tramp-ssh.el ends here
