;;; init-grip-preview.el --- Preview special Markdown buffers -*- lexical-binding: t; -*-

;;; Commentary:
;;
;; 上游 grip-mode 的 `grip-start-preview' 要求 buffer 访问文件；go-grip 又只
;; 服务 Markdown 文件所在目录。因此 non-file / unsaved / AI 结果 buffer 需要
;; 一个专门的预览工作区：
;;
;;   - 本地 buffer：在临时目录生成 doc.md，把图片 symlink/copy 到 assets/，
;;     再把 Markdown/HTML 图片链接改写为 assets/...。
;;   - TRAMP buffer：优先复用 init-grip-remote 的 port-map 后端，把 doc.md 写
;;     到远程目录并启动远程 go-grip；失败时回退到本地工作区并复制远程图片。
;;
;; 该文件只处理 special buffer；普通 file-backed Markdown 继续走上游逻辑。

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)

(declare-function grip-mode "grip-mode" (&optional arg))
(declare-function grip-start-process "grip-mode" ())
(declare-function grip-stop-preview "grip-mode" ())
(declare-function grip--kill-process "grip-mode" ())
(declare-function grip--preview-1 "grip-mode" ())
(declare-function grip--refresh "grip-mode" (&rest _))
(declare-function my/grip--abort-port-map "init-grip-remote" (tunnel remote-proc))
(declare-function my/grip--abort-preview-mode "init-grip-remote" ())
(declare-function my/grip--rethrow-error "init-grip-remote" (err))
(declare-function my/grip--activate-port-map "init-grip-remote"
                  (md-file remote-proc tunnel remote-port local-port))
(declare-function my/grip--check-remote-prerequisites "init-grip-remote" (dir))
(declare-function my/grip--find-free-local-port "init-grip-remote" ())
(declare-function my/grip--process-output "init-grip-remote" (proc))
(declare-function my/grip--start-remote-go-grip "init-grip-remote" (md-dir md-file))
(declare-function my/grip--start-tunnel "init-grip-remote"
                  (md-dir local-port remote-port))
(declare-function my/grip--stop-port-map "init-grip-remote" ())
(declare-function my/grip--wait-remote-port "init-grip-remote" (proc timeout))

(defvar grip-command)
(defvar grip-preview-host)
(defvar grip-real-time-refresh)
(defvar grip--port)
(defvar grip--preview-file)
(defvar grip--process)
(defvar my/grip-remote-port-map-fallback)
(defvar my/grip-remote-port-map-timeout)
(defvar my/grip-remote-preview-backend)

(defcustom my/grip-preview-max-copy-size (* 20 1024 1024)
  "预览图片复制到工作区时的最大字节数。
本地图片优先使用 symlink，不受此限制；远程图片或 symlink 失败时会复制。"
  :type 'integer
  :group 'my/grip)

(defcustom my/grip-preview-allowed-extensions
  '("png" "jpg" "jpeg" "gif" "svg" "webp" "bmp" "avif" "ico")
  "允许暂存到预览工作区的文件扩展名。
默认只处理图片；如确需 PDF 等附件，可自行加入对应扩展名。"
  :type '(repeat string)
  :group 'my/grip)

(defcustom my/grip-preview-allow-outside-base nil
  "是否允许暂存 base 目录和 org attach 目录之外的图片。
默认 nil，避免 AI/第三方 Markdown 通过绝对路径或 `..' 把任意本地文件
暴露到本地 go-grip；确认内容可信时可设为 t。"
  :type 'boolean
  :group 'my/grip)

(defcustom my/grip-preview-allow-controller-files nil
  "远程预览时是否允许暂存本机文件。
默认 nil；远程 base 下只接受远程路径，避免把 controller 文件传到远端。"
  :type 'boolean
  :group 'my/grip)

(defvar my/grip-preview--active-workspaces nil
  "当前活动的预览工作区列表，用于 kill-emacs 清理。")

(defvar my/grip-preview--local-processes nil
  "当前由 special preview 启动的本地 go-grip 进程列表。")

(defvar-local my/grip--preview-workspace nil
  "当前 buffer 的预览工作区 plist。
包含 :root、:doc、:assets、:assets-url、:base、:remote、:asset-cache、:buffer。")

(defvar-local my/grip-preview-as-markdown nil
  "非 nil 时把当前 buffer 当作 Markdown 预览。
用于 `my/git-ai-findings-mode' 这类只借用 markdown font-lock 的 major mode。")

(defvar-local my/grip-preview--remote-refresh-timer nil
  "远程预览的 idle 刷新 timer。")

(defvar my/grip-preview--image-reference-ids nil
  "当前文档中被图片引用使用的 reference id 列表。")

;;; 基础路径与判断

(defun my/grip-preview--local-temp-directory ()
  "返回本地临时目录；即使当前 buffer 的 temporary-file-directory 是远程路径。"
  (let ((dir temporary-file-directory))
    (if (condition-case nil (file-remote-p dir) (error t))
        (file-name-as-directory (or (getenv "TMPDIR") (getenv "TEMP") "/tmp"))
      dir)))

(defun my/grip-preview--remote-path-p (path)
  "判断 PATH 是否远程文件；未知 TRAMP method 也按远程处理。"
  (and path
       (condition-case nil (file-remote-p path) (error t))))

(defun my/grip-preview--base-directory ()
  "返回相对引用应解析到的目录。"
  (cond
   (buffer-file-name
    (file-name-directory buffer-file-name))
   (default-directory
    default-directory)))

(defun my/grip-preview--markdown-buffer-p ()
  "判断当前 buffer 是否应按 Markdown 预览。"
  (or (derived-mode-p 'markdown-mode 'markdown-ts-mode 'gfm-mode)
      my/grip-preview-as-markdown))

(defun my/grip-preview--special-buffer-p ()
  "判断当前 buffer 是否需要 special-buffer 预览路径。"
  (and (my/grip-preview--markdown-buffer-p)
       (or (null buffer-file-name)
           (not (condition-case nil
                    (file-exists-p buffer-file-name)
                  (error nil)))
           my/grip-preview-as-markdown)))

(defun my/grip-preview--under-base-p (path base)
  "判断 PATH 是否位于 BASE 目录下。"
  (and base
       path
       (string-prefix-p
        (file-name-as-directory (expand-file-name base))
        (expand-file-name path))))

(defun my/grip-preview--remote-host-path (path base)
  "当 BASE 是远程目录时，把绝对本地路径 PATH 解释为 BASE 主机上的路径。"
  (if (and (my/grip-preview--remote-path-p base)
           (file-name-absolute-p path)
           (not (my/grip-preview--remote-path-p path)))
      (let ((prefix (condition-case nil
                        (file-remote-p base)
                      (error nil))))
        (if prefix
            (let ((remote-path (concat prefix path)))
              (if (string-prefix-p "~" path)
                  (condition-case nil
                      (expand-file-name remote-path)
                    (error remote-path))
                remote-path))
          path))
    path))

(defun my/grip-preview--canonical-path (path)
  (condition-case nil
      (file-truename path)
    (error nil)))

(defun my/grip-preview--under-root-p (path root)
  "判断 PATH 的真实路径是否位于 ROOT 目录下。"
  (let ((path (my/grip-preview--canonical-path path))
        (root (my/grip-preview--canonical-path root)))
    (and path
         root
         (string-prefix-p (file-name-as-directory root) path))))

(defun my/grip-preview--extension-allowed-p (path)
  (let ((extension (downcase (or (file-name-extension path) ""))))
    (member extension my/grip-preview-allowed-extensions)))

(defun my/grip-preview--source-allowed-p (path workspace)
  "判断 PATH 是否允许被暂存到 WORKSPACE。"
  (let* ((base (plist-get workspace :base))
         (base-remote (my/grip-preview--remote-path-p base))
         (source-remote (my/grip-preview--remote-path-p path)))
    (and (my/grip-preview--extension-allowed-p path)
         ;; 远程预览不接受 controller-local 文件，避免把本机文件传到远端。
         (or (not base-remote)
             source-remote
             (bound-and-true-p my/grip-preview-allow-controller-files))
         (or (my/grip-preview--under-root-p path base)
             (and (boundp 'org-attach-id-dir)
                  org-attach-id-dir
                  (my/grip-preview--under-root-p path org-attach-id-dir))
             (bound-and-true-p my/grip-preview-allow-outside-base)))))

(defun my/grip-preview--decode-target (target)
  "解析 TARGET，返回 (PATH URL-SUFFIX FILE-URL-P)；不支持的 file URL 返回 nil。"
  (let* ((suffix-start (string-match "[?#]" target))
         (url-suffix (if suffix-start
                         (substring target suffix-start)
                       ""))
         (path-part (if suffix-start
                        (substring target 0 suffix-start)
                      target)))
    (if (string-match-p "\\`file:" path-part)
        (condition-case nil
            (let ((url (url-generic-parse-url path-part)))
              (when (equal (url-type url) "file")
                (let ((host (url-host url)))
                  (when (or (null host)
                            (string-empty-p host)
                            (string= host "localhost"))
                    (list (url-unhex-string (url-filename url))
                          url-suffix
                          t)))))
          (error nil))
      (list (url-unhex-string path-part) url-suffix nil))))

(defun my/grip-preview--resolve-absolute-target (path base)
  "解析 Markdown 中以 / 开头的目标。
Markdown 的 `/img/a.png' 是 server-root 相对路径，go-grip 的 root 是
BASE；若该文件存在则优先按 BASE 解析，否则回退到文件系统绝对路径。"
  (let* ((root-relative (and (string-prefix-p "/" path)
                             (not (string-prefix-p "//" path))
                             (not (my/grip-preview--remote-path-p path))))
         (base-relative (and root-relative
                             (my/grip-preview--remote-host-path
                              (expand-file-name
                               (string-remove-prefix "/" path) base)
                              base)))
         (absolute (my/grip-preview--remote-host-path path base)))
    (cond
     ((and root-relative
           (condition-case nil (file-regular-p base-relative) (error nil)))
      base-relative)
     ((condition-case nil (file-regular-p absolute) (error nil))
      absolute)
     (root-relative base-relative)
     (t absolute))))

;;; 工作区与资源暂存

(defun my/grip-preview--new-asset-cache ()
  (make-hash-table :test #'equal))

(defun my/grip-preview--make-local-workspace ()
  "创建本地预览工作区。"
  (let* ((temporary-file-directory (my/grip-preview--local-temp-directory))
         (root (make-temp-file "emacs-grip-preview-" t))
         (assets (expand-file-name "assets" root)))
    (make-directory assets t)
    (list :root root
          :doc (expand-file-name "doc.md" root)
          :assets assets
          :assets-url "assets"
          :base (or (my/grip-preview--base-directory) default-directory)
          :remote nil
          :buffer (current-buffer)
          :asset-cache (my/grip-preview--new-asset-cache))))

(defun my/grip-preview--make-remote-workspace (base)
  "在远程 BASE 下创建预览工作区。"
  (let* ((unique (format "%s-%s" (float-time) (random 1000000)))
         (doc (expand-file-name
               (format ".emacs-grip-preview-%s.md" unique) base))
         (assets (expand-file-name
                  (format ".emacs-grip-assets-%s" unique) base)))
    (list :root base
          :doc doc
          :assets assets
          :assets-url (file-name-nondirectory assets)
          :base base
          :remote t
          :buffer (current-buffer)
          :asset-cache (my/grip-preview--new-asset-cache))))

(defun my/grip-preview--asset-name (path)
  "根据 PATH 生成唯一、URL-safe 的资产文件名。"
  (let* ((hash (substring (secure-hash 'sha1 (expand-file-name path)) 0 10))
         (name (file-name-nondirectory path))
         (name (replace-regexp-in-string "[^A-Za-z0-9._-]" "_" name))
         (name (if (string-empty-p name) "asset" name)))
    (format "%s-%s" hash name)))

(defun my/grip-preview--copy-file-safe (source dest)
  "复制 SOURCE 到 DEST；超过 `my/grip-preview-max-copy-size' 时跳过。"
  (let ((size (ignore-errors
                (file-attribute-size (file-attributes source)))))
    (cond
     ((and size (> size my/grip-preview-max-copy-size))
      (message "grip preview: 跳过过大文件 %s (%s bytes)" source size)
      nil)
     (t
      (condition-case err
          (progn (copy-file source dest t) t)
        (error
         (message "grip preview: 复制失败 %s: %s"
                  source (error-message-string err))
         nil))))))

(defun my/grip-preview--refresh-cached-asset (source asset)
  "如果 ASSET 是 copy，刷新它。本地源每次刷新都重拷，远程源比较 mtime/size。"
  (when (and (file-regular-p asset)
             (not (file-symlink-p asset)))
    (if (my/grip-preview--remote-path-p source)
        (let ((source-time (ignore-errors
                             (file-attribute-modification-time
                              (file-attributes source))))
              (asset-time (ignore-errors
                            (file-attribute-modification-time
                             (file-attributes asset))))
              (source-size (ignore-errors
                             (file-attribute-size (file-attributes source))))
              (asset-size (ignore-errors
                            (file-attribute-size (file-attributes asset)))))
          (when (and source-time asset-time
                     (or (time-less-p asset-time source-time)
                         (and source-size asset-size
                              (/= source-size asset-size))))
            (my/grip-preview--copy-file-safe source asset)))
      (my/grip-preview--copy-file-safe source asset))))

(defun my/grip-preview--stage-file (path workspace)
  "把 PATH 暂存到 WORKSPACE 的 assets 目录，返回相对资产路径或 nil。"
  (let* ((assets-dir (plist-get workspace :assets))
         (assets-url (plist-get workspace :assets-url))
         (cache (plist-get workspace :asset-cache))
         (key (expand-file-name path))
         (cached (gethash key cache)))
    (or (when cached
          (let ((asset (expand-file-name
                        (file-name-nondirectory cached) assets-dir)))
            (when (file-exists-p asset)
              (my/grip-preview--refresh-cached-asset path asset)
              cached)))
        (condition-case err
            (when (file-regular-p path)
              (let* ((name (my/grip-preview--asset-name path))
                     (asset (expand-file-name name assets-dir)))
                (make-directory assets-dir t)
                (unless (file-exists-p asset)
                  (cond
                   ((or (plist-get workspace :remote)
                        (my/grip-preview--remote-path-p path)
                        (my/grip-preview--remote-path-p asset))
                    (my/grip-preview--copy-file-safe path asset))
                   (t
                    (condition-case nil
                        (make-symbolic-link path asset)
                      (error (my/grip-preview--copy-file-safe path asset))))))
                (when (file-exists-p asset)
                  (puthash key (concat assets-url "/" name) cache)
                  (concat assets-url "/" name))))
          (error
           (message "grip preview: 无法暂存 %s: %s"
                    path (error-message-string err))
           nil)))))

;;; 链接解析与改写

(defun my/grip-preview--split-target (spec)
  "把 SPEC 拆成 (PATH . SUFFIX)，保留 title 和 <...> 写法。"
  (let ((spec (string-trim spec)))
    (cond
     ((string-match "\\`<\\([^>]+\\)>\\(.*\\)\\'" spec)
      (cons (match-string 1 spec)
            (string-trim-left (match-string 2 spec))))
     ((string-match "\\`\\([^ \t]+\\)\\([ \t].*\\)\\'" spec)
      (cons (match-string 1 spec)
            (string-trim-left (match-string 2 spec))))
     (t
      (cons spec "")))))

(defun my/grip-preview--normalize-target (spec base workspace)
  "把图片引用 SPEC 规范化为 go-grip 可访问的路径。
相对 BASE 解析；需要且允许时暂存到 WORKSPACE。返回 nil 表示保持原样。"
  (let ((spec (string-trim spec)))
    (unless (or (string-empty-p spec)
                (string-match-p "\\`\\(?:https?\\|data\\|mailto\\):" spec))
      (let* ((parts (my/grip-preview--split-target spec))
             (target (car parts))
             (title-suffix (cdr parts))
             (decoded-parts (my/grip-preview--decode-target target)))
        (when decoded-parts
          (let* ((decoded (nth 0 decoded-parts))
                 (url-suffix (nth 1 decoded-parts))
                 (file-url (nth 2 decoded-parts))
                 (relative (not (file-name-absolute-p decoded)))
                 (path (cond
                        (relative
                         (expand-file-name decoded base))
                        (file-url
                         (my/grip-preview--remote-host-path decoded base))
                        (t
                         (my/grip-preview--resolve-absolute-target
                          decoded base)))))
            (cond
             ;; 远程工作区的相对图片由远程 go-grip 直接服务；仍检查 canonical
             ;; 边界，防止 base 内的 symlink 把任意文件带出允许范围。
             ((and (plist-get workspace :remote)
                   relative
                   (my/grip-preview--under-base-p path base))
              (if (my/grip-preview--source-allowed-p path workspace)
                  nil
                (message "grip preview: 阻止越界图片 %s" path)
                "data:,"))
             ((condition-case nil (file-regular-p path) (error nil))
              (if (my/grip-preview--source-allowed-p path workspace)
                  (let ((asset (my/grip-preview--stage-file path workspace)))
                    (when asset
                      (concat asset
                              url-suffix
                              (if (string-empty-p title-suffix)
                                  ""
                                (concat " " title-suffix)))))
                (message "grip preview: 跳过未授权或非图片文件 %s" path)
                nil)))))))))

(defun my/grip-preview--inline-code-ranges (text)
  "返回 TEXT 中 inline code span 的 (START . END) 列表。"
  (let ((pos 0)
        (open-start nil)
        (open-length nil)
        ranges)
    (while (string-match "`+" text pos)
      (let* ((start (match-beginning 0))
             (length (- (match-end 0) start))
             (escaped (and (> start 0)
                           (eq (aref text (1- start)) ?\\))))
        (unless escaped
          (if (null open-length)
              (setq open-start start
                    open-length length)
            (when (= length open-length)
              (push (cons open-start (match-end 0)) ranges)
              (setq open-start nil
                    open-length nil))))
        (setq pos (match-end 0))))
    ranges))

(defun my/grip-preview--inside-inline-code-p (line-start pos)
  "判断 POS 是否位于 LINE-START 起算的 inline code span 中。"
  (save-match-data
    (let* ((line (buffer-substring-no-properties line-start (line-end-position)))
           (offset (- pos line-start))
           (ranges (my/grip-preview--inline-code-ranges line)))
      (cl-some (lambda (range)
                 (and (>= offset (car range))
                      (< offset (cdr range))))
               ranges))))

(defun my/grip-preview--rewrite-line (base workspace)
  "改写当前行的图片链接。"
  (save-excursion
    (goto-char (line-beginning-position))
    (while (re-search-forward
            "!\\[\\(?:[^][]\\|\\[[^][]*\\]\\)*\\](\\([^()]*\\(?:([^()]*)[^()]*\\)*\\))"
            (line-end-position) t)
      (let ((spec (match-string 1))
            (match-start (match-beginning 0)))
        (unless (my/grip-preview--inside-inline-code-p
                 (line-beginning-position) match-start)
          (let ((new (save-match-data
                       (my/grip-preview--normalize-target
                        spec base workspace))))
            (when new
              (replace-match new t t nil 1))))))

    (goto-char (line-beginning-position))
    (while (re-search-forward
            "<img\\b[^>]*?[ \t]src[ \t]*=[ \t]*\\(?:\"\\([^\"]+\\)\"\\|'\\([^']+\\)'\\|\\([^ \t>]+\\)\\)"
            (line-end-position) t)
      (let* ((subexp (cond ((match-string 1) 1)
                           ((match-string 2) 2)
                           (t 3)))
             (spec (match-string subexp))
             (match-start (match-beginning 0)))
        (unless (my/grip-preview--inside-inline-code-p
                 (line-beginning-position) match-start)
          (let ((new (save-match-data
                       (my/grip-preview--normalize-target
                        spec base workspace))))
            (when new
              (replace-match new t t nil subexp))))))

    (goto-char (line-beginning-position))
    (when (re-search-forward "^[ \t]*\\[\\([^]^][^]]*\\)\\]:[ \t]*\\(.*\\)$"
                            (line-end-position) t)
      (let ((id (match-string 1))
            (spec (match-string 2)))
        (when (member (my/grip-preview--normalize-reference-id id)
                      my/grip-preview--image-reference-ids)
          (let ((new (save-match-data
                       (my/grip-preview--normalize-target
                        spec base workspace))))
            (when new
              (replace-match (format "[%s]: %s" id new) t t))))))))

(defun my/grip-preview--fence-info (line)
  "返回 LINE 的 (FENCE-CHAR FENCE-LENGTH TRAILING)，非 fence 返回 nil。"
  (let ((line (replace-regexp-in-string
               "\\`[ \t]*\\(?:>[ \t]*\\)+" "" line)))
    (setq line (replace-regexp-in-string
                "\\`[ \t]*\\(?:[-*+]\\|[0-9]+\\.\\)[ \t]+" "" line))
    (when (string-match "^[ \t]*\\(`\\{3,\\}\\|~\\{3,\\}\\)" line)
      (let ((fence (match-string 1 line)))
        (list (aref fence 0)
              (length fence)
              (string-trim (substring line (match-end 0))))))))

(defun my/grip-preview--indented-code-line-p (line)
  "判断 LINE 是否是四空格或 tab 缩进的 code block 行。"
  (or (string-prefix-p "\t" line)
      (string-prefix-p "    " line)))

(defun my/grip-preview--normalize-reference-id (id)
  "按 CommonMark 规则规范化 reference label。"
  (downcase (replace-regexp-in-string
             "[ \t\n\r]+" " " (string-trim id))))

(defun my/grip-preview--collect-image-reference-ids-in-line ()
  "收集当前行中被图片引用使用的 reference id。"
  (let (ids)
    (save-excursion
      (goto-char (line-beginning-position))
      (while (re-search-forward
              "!\\[\\([^][]*\\)\\]\\[\\([^][]*\\)\\]"
              (line-end-position) t)
        (let ((id (if (string-empty-p (match-string 2))
                      (match-string 1)
                    (match-string 2))))
          (unless (or (string-empty-p id)
                      (my/grip-preview--inside-inline-code-p
                       (line-beginning-position) (match-beginning 0)))
            (push (my/grip-preview--normalize-reference-id id) ids))))
      (goto-char (line-beginning-position))
      (while (re-search-forward "!\\[\\([^][]*\\)\\]"
                                (line-end-position) t)
        (unless (memq (char-after) '(?\( ?\[))
          (let ((id (match-string 1)))
            (unless (or (string-empty-p id)
                        (my/grip-preview--inside-inline-code-p
                         (line-beginning-position) (match-beginning 0)))
              (push (my/grip-preview--normalize-reference-id id)
                    ids))))))
    ids))

(defun my/grip-preview--collect-image-reference-ids ()
  "收集当前 buffer 中被图片引用使用的 reference id。"
  (let (ids)
    (goto-char (point-min))
    (let ((fence-char nil)
          (fence-length 0))
      (while (not (eobp))
        (let* ((line (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))
               (info (and (not (my/grip-preview--indented-code-line-p line))
                          (my/grip-preview--fence-info line))))
          (cond
           ((null fence-char)
            (if info
                (setq fence-char (nth 0 info)
                      fence-length (nth 1 info))
              (unless (my/grip-preview--indented-code-line-p line)
                (setq ids
                      (append
                       (my/grip-preview--collect-image-reference-ids-in-line)
                       ids)))))
           ((and info
                 (eq (nth 0 info) fence-char)
                 (>= (nth 1 info) fence-length)
                 (string-empty-p (nth 2 info)))
            (setq fence-char nil
                  fence-length 0))
           (t nil)))
        (forward-line 1)))
    (delete-dups ids)))

(defun my/grip-preview--rewrite-images (base workspace)
  "改写当前 buffer 中的图片引用；跳过 fenced/indented code block。"
  (let ((my/grip-preview--image-reference-ids
         (my/grip-preview--collect-image-reference-ids)))
    (goto-char (point-min))
    (let ((fence-char nil)
          (fence-length 0))
      (while (not (eobp))
        (let* ((line (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))
               (info (and (not (my/grip-preview--indented-code-line-p line))
                          (my/grip-preview--fence-info line))))
          (cond
           ((null fence-char)
            (if info
                (setq fence-char (nth 0 info)
                      fence-length (nth 1 info))
              (unless (my/grip-preview--indented-code-line-p line)
                (my/grip-preview--rewrite-line base workspace))))
           ((and info
                 (eq (nth 0 info) fence-char)
                 (>= (nth 1 info) fence-length)
                 (string-empty-p (nth 2 info)))
            (setq fence-char nil
                  fence-length 0))
           (t nil)))
        (forward-line 1)))))

(defun my/grip-preview--write-doc (workspace)
  "规范化当前 buffer，并写入 WORKSPACE 的 doc.md。"
  (let ((base (plist-get workspace :base))
        (doc (plist-get workspace :doc))
        (source (current-buffer)))
    (with-temp-buffer
      (insert-buffer-substring-no-properties source)
      (setq-local case-fold-search t)
      (my/grip-preview--rewrite-images base workspace)
      (write-region (point-min) (point-max) doc nil 'quiet))))

;;; 本地预览

(defun my/grip-preview--register-process (proc)
  (push proc my/grip-preview--local-processes))

(defun my/grip-preview--unregister-process (proc)
  (setq my/grip-preview--local-processes
        (delq proc my/grip-preview--local-processes)))

(defun my/grip-preview--register-workspace (workspace)
  (push workspace my/grip-preview--active-workspaces))

(defun my/grip-preview--unregister-workspace (workspace)
  (setq my/grip-preview--active-workspaces
        (delq workspace my/grip-preview--active-workspaces)))

(defun my/grip-preview--stop-existing-preview ()
  "停止当前 buffer 已有的预览，避免重复启动留下孤儿进程或工作区。"
  (when (or my/grip--preview-workspace
            (process-live-p grip--process)
            (bound-and-true-p my/grip--port-map-active))
    (grip-stop-preview)))

(defun my/grip-preview--local-sentinel (proc event)
  "本地 go-grip 异常退出时清理工作区。"
  (when (memq (process-status proc) '(exit signal))
    (let ((buffer (process-get proc 'my/grip-preview-buffer)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (unless (process-get proc 'my/grip-preview-disarmed)
            (my/grip-preview--unregister-process proc)
            (message "grip preview: 本地 go-grip 已退出 (%s)" event)
            (when (bound-and-true-p grip-mode)
              (ignore-errors (grip-mode -1)))
            (unless (bound-and-true-p grip-mode)
              (remove-hook 'after-change-functions #'grip--refresh t)
              (remove-hook 'kill-buffer-hook #'grip-stop-preview t)
              (remove-hook 'kill-emacs-hook #'grip-stop-preview t)
              (setq grip--process nil
                    grip--preview-file nil)
              (my/grip-preview--cleanup
               my/grip--preview-workspace))))))))

(defun my/grip-preview--start-local-process (workspace)
  "在 WORKSPACE 中启动本地 go-grip。"
  (let ((default-directory (plist-get workspace :root))
        (doc (plist-get workspace :doc))
        (buffer (current-buffer)))
    (setq grip--preview-file doc)
    (setq-local grip-real-time-refresh t)
    (add-hook 'kill-buffer-hook #'grip-stop-preview nil t)
    (add-hook 'kill-emacs-hook #'grip-stop-preview nil t)
    (let ((buffer-file-name doc))
      (grip-start-process))
    (unless (process-live-p grip--process)
      (error "grip preview: 本地 go-grip 未启动"))
    (process-put grip--process 'my/grip-preview-buffer buffer)
    (set-process-sentinel grip--process #'my/grip-preview--local-sentinel)
    (my/grip-preview--register-process grip--process)))

(defun my/grip-preview--start-local ()
  "从当前 buffer 启动本地预览工作区。"
  (my/grip-preview--stop-existing-preview)
  (let ((workspace (my/grip-preview--make-local-workspace))
        (success nil))
    (setq my/grip--preview-workspace workspace)
    (my/grip-preview--register-workspace workspace)
    (unwind-protect
        (progn
          (my/grip-preview--write-doc workspace)
          (my/grip-preview--start-local-process workspace)
          (setq success t))
      (unless success
        (when (processp grip--process)
          (my/grip-preview--unregister-process grip--process)
          (process-put grip--process 'my/grip-preview-disarmed t))
        (when (fboundp 'grip--kill-process)
          (ignore-errors (grip--kill-process)))
        (when (process-live-p grip--process)
          (ignore-errors (delete-process grip--process)))
        (setq grip--process nil
              grip--preview-file nil)
        (remove-hook 'after-change-functions #'grip--refresh t)
        (remove-hook 'kill-buffer-hook #'grip-stop-preview t)
        (remove-hook 'kill-emacs-hook #'grip-stop-preview t)
        (when (bound-and-true-p grip-mode)
          (ignore-errors (grip-mode -1)))
        (my/grip-preview--cleanup workspace)))))

;;; 远程预览

(defun my/grip-preview--cancel-remote-refresh ()
  "取消当前 buffer 的远程刷新 timer 和 hook。"
  (when (timerp my/grip-preview--remote-refresh-timer)
    (cancel-timer my/grip-preview--remote-refresh-timer))
  (setq my/grip-preview--remote-refresh-timer nil)
  (remove-hook 'after-change-functions
               #'my/grip-preview--schedule-remote-refresh t))

(defun my/grip-preview--schedule-remote-refresh (&rest _)
  "为远程预览安排一次 idle 刷新。"
  (when my/grip--preview-workspace
    (when (timerp my/grip-preview--remote-refresh-timer)
      (cancel-timer my/grip-preview--remote-refresh-timer))
    (setq my/grip-preview--remote-refresh-timer
          (run-with-idle-timer
           0.5 nil
           (lambda (buffer)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (setq my/grip-preview--remote-refresh-timer nil)
                 (when my/grip--preview-workspace
                   (condition-case err
                       (my/grip-preview--write-doc
                        my/grip--preview-workspace)
                     (error
                      (message "grip preview: 远程刷新失败: %s"
                               (error-message-string err))))))))
           (current-buffer)))))

(defun my/grip-preview--start-remote (base)
  "在远程 BASE 上启动 go-grip + SSH tunnel 预览。
失败时清理工作区并 signal。"
  (my/grip-preview--stop-existing-preview)
  (let* ((workspace (my/grip-preview--make-remote-workspace base))
         (doc (plist-get workspace :doc))
         (md-dir (file-name-directory doc))
         (remote-proc nil)
         (tunnel nil)
         (remote-port nil)
         (local-port nil)
         (success nil))
    (setq my/grip--preview-workspace workspace)
    (my/grip-preview--register-workspace workspace)
    (unwind-protect
        (progn
          (my/grip--check-remote-prerequisites md-dir)
          (my/grip-preview--write-doc workspace)
          (message "grip preview: 启动远程 go-grip (%s)..." (buffer-name))
          (setq remote-proc (my/grip--start-remote-go-grip md-dir doc))
          (setq remote-port
                (my/grip--wait-remote-port
                 remote-proc my/grip-remote-port-map-timeout))
          (setq local-port (my/grip--find-free-local-port))
          (setq tunnel
                (my/grip--start-tunnel md-dir local-port remote-port))
          (my/grip--activate-port-map doc remote-proc tunnel
                                      remote-port local-port)
          (add-hook 'after-change-functions
                    #'my/grip-preview--schedule-remote-refresh nil t)
          (let ((buffer-file-name doc)
                (grip-real-time-refresh nil))
            (grip--preview-1))
          (setq success t))
      (unless success
        (ignore-errors (my/grip--abort-port-map tunnel remote-proc))
        (my/grip-preview--cleanup workspace)))))

;;; 启动/停止/刷新 advice

(defun my/grip-preview--start-advice (orig &rest args)
  "为非文件、未保存和 special major mode buffer 提供预览。"
  (let* ((base (my/grip-preview--base-directory))
         (special (my/grip-preview--special-buffer-p))
         (remote-base (and base (my/grip-preview--remote-path-p base))))
    (cond
     ((and special remote-base
           (eq (bound-and-true-p my/grip-remote-preview-backend) 'port-map))
      (condition-case err
          (my/grip-preview--start-remote base)
        (error
         (if (and (bound-and-true-p my/grip-remote-port-map-fallback)
                  (not (eq (car err) 'my/grip-dependency-error)))
             (progn
               (message
                "grip preview: 远程预览失败: %s；回退到本地工作区"
                (error-message-string err))
               (my/grip-preview--start-local))
           (my/grip--abort-preview-mode)
           (my/grip--rethrow-error err)))))
     (special
      (my/grip-preview--start-local))
     (t
      (apply orig args)))))

(defun my/grip-preview--refresh-advice (orig &rest args)
  "工作区激活时用规范化后的文档响应 grip 刷新。"
  (if my/grip--preview-workspace
      (condition-case err
          (my/grip-preview--write-doc my/grip--preview-workspace)
        (error
         (message "grip preview: 刷新失败: %s" (error-message-string err))))
    (apply orig args)))

(defun my/grip-preview--cleanup (workspace)
  "清理 WORKSPACE 的临时文件与 timer。"
  (when workspace
    (let ((buffer (plist-get workspace :buffer)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (my/grip-preview--cancel-remote-refresh)
          (when (eq my/grip--preview-workspace workspace)
            (setq my/grip--preview-workspace nil)))))
    (let ((remote (plist-get workspace :remote))
          (root (plist-get workspace :root))
          (doc (plist-get workspace :doc))
          (assets (plist-get workspace :assets)))
      (if remote
          (progn
            (when doc
              (ignore-errors
                (when (file-exists-p doc) (delete-file doc))))
            (when assets
              (ignore-errors
                (when (file-directory-p assets)
                  (delete-directory assets t)))))
        (when root
          (ignore-errors
            (when (file-directory-p root)
              (delete-directory root t))))))
    (my/grip-preview--unregister-workspace workspace)
    (when (eq my/grip--preview-workspace workspace)
      (setq my/grip--preview-workspace nil))))

(defun my/grip-preview--cleanup-all ()
  "Emacs 退出时清理所有预览工作区与本地进程。"
  (dolist (proc (copy-sequence my/grip-preview--local-processes))
    (when (process-live-p proc)
      (process-put proc 'my/grip-preview-disarmed t)
      (ignore-errors (delete-process proc))))
  (setq my/grip-preview--local-processes nil)
  (dolist (workspace (copy-sequence my/grip-preview--active-workspaces))
    (condition-case err
        (my/grip-preview--cleanup workspace)
      (error
       (message "grip preview: 退出清理失败: %s"
                (error-message-string err))))))

(add-hook 'kill-emacs-hook #'my/grip-preview--cleanup-all)

(defun my/grip-preview--stop-advice (orig &rest args)
  "停止预览后清理工作区。"
  (let ((workspace my/grip--preview-workspace))
    (when (and workspace
               (not (plist-get workspace :remote))
               (processp grip--process))
      (my/grip-preview--unregister-process grip--process)
      (process-put grip--process 'my/grip-preview-disarmed t))
    (unwind-protect
        (apply orig args)
      (my/grip-preview--cleanup workspace))))

(defun my/grip-preview--stop-port-map-advice (orig &rest args)
  "port-map 停止（包括 sentinel）后清理工作区。"
  (let ((workspace my/grip--preview-workspace))
    (unwind-protect
        (apply orig args)
      (my/grip-preview--cleanup workspace))))

;;; 用户命令

;;;###autoload
(defun my/grip-refresh-preview ()
  "重新规范化并写入当前预览工作区的 doc.md。
用于远程/外部图片文件变化但没有编辑 buffer 的场景。"
  (interactive)
  (if my/grip--preview-workspace
      (progn
        (my/grip-preview--write-doc my/grip--preview-workspace)
        (message "grip preview: 已刷新"))
    (user-error "当前 buffer 没有 grip 预览")))

;;;###autoload
(defun my/grip-preview-buffer ()
  "把当前 buffer 当作 Markdown 预览。"
  (interactive)
  (unless (require 'grip-mode nil t)
    (user-error "grip-mode 不可用"))
  (if (bound-and-true-p grip-mode)
      (grip-mode -1)
    (unless (derived-mode-p 'markdown-mode 'markdown-ts-mode 'gfm-mode)
      (setq-local my/grip-preview-as-markdown t))
    (condition-case err
        (grip-mode 1)
      (error
       (when (bound-and-true-p grip-mode)
         (ignore-errors (grip-mode -1)))
       (signal (car err) (cdr err))))))

;;; 注册

;; `my/grip-preview--start-advice' 处理非文件/未保存/远程临时文档，必须始终比
;; remote 包装更外层（depth 更小）；否则先加载 remote 后，未保存远程文件会先
;; 进入 port-map 分支而绕过临时文档生成。
(with-eval-after-load 'grip-mode
  (unless (advice-member-p #'my/grip-preview--start-advice
                           'grip-start-preview)
    (advice-add 'grip-start-preview :around
                #'my/grip-preview--start-advice '((depth . -20))))
  (unless (advice-member-p #'my/grip-preview--refresh-advice
                           'grip--refresh)
    (advice-add 'grip--refresh :around
                #'my/grip-preview--refresh-advice))
  (unless (advice-member-p #'my/grip-preview--stop-advice
                           'grip-stop-preview)
    (advice-add 'grip-stop-preview :around
                #'my/grip-preview--stop-advice '((depth . -20)))))

;; 无论 preview 与 remote 哪个先加载，都在 remote 就绪后安装 port-map 清理 advice。
(with-eval-after-load 'init-grip-remote
  (unless (advice-member-p #'my/grip-preview--stop-port-map-advice
                           'my/grip--stop-port-map)
    (advice-add 'my/grip--stop-port-map :around
                #'my/grip-preview--stop-port-map-advice)))

(provide 'init-grip-preview)
;;; init-grip-preview.el ends here
