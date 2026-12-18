;;; init-vertico.el --- Vertico configuration -*- coding: utf-8; -*-

;;; Commentary:
;;
;; Vertico completion configuration.

;;; Code:

(use-package vertico
  :commands (vertico-mode)
  :init
  (my/add-extra-folder-to-load-path "vertico" '("extensions"))
  (vertico-mode)

  ;; Different scroll margin
  ;; (setq vertico-scroll-margin 0)

  ;; Show more candidates
  ;; (setq vertico-count 20)

  ;; Grow and shrink the Vertico minibuffer
  ;; (setq vertico-resize t)

  ;; Optionally enable cycling for `vertico-next' and `vertico-previous'.
  ;; (setq vertico-cycle t)
  :bind (:map vertico-map
              ;; ("M-p" . #'vertico-previous)
              ;; ("M-n" . #'vertico-next)
              ("M-k" . #'vertico-previous)
              ("M-j" . #'vertico-next)
              ("M-I" . #'vertico-scroll-down)
              ("M-K" . #'vertico-scroll-up)
              ("M-P" . #'previous-history-element)
              ("M-N" . #'next-history-element)
              )
  :config
  (use-package orderless
    :after simple
    :init
    ;; Configure a custom style dispatcher (see the Consult wiki)
    ;; (setq orderless-style-dispatchers '(+orderless-dispatch)
    ;;       orderless-component-separator #'orderless-escapable-split-on-space)
    (setq completion-styles '(orderless basic)
          completion-category-defaults nil
          completion-category-overrides '((file (styles partial-completion)))))

  ;; Use `consult-completion-in-region' if Vertico is enabled.
  ;; Otherwise use the default `completion--in-region' function.
  (setq completion-in-region-function
	(lambda (&rest args)
          (apply (if vertico-mode
                     #'consult-completion-in-region
                   #'completion--in-region)
		 args)))
  )

;; Configure directory extension.
(use-package vertico-directory
  :after vertico
  :ensure nil
  ;; More convenient directory navigation commands
  :bind (:map vertico-map
              ("RET" . vertico-directory-enter)
              ("DEL" . vertico-directory-delete-char)
              ("M-DEL" . vertico-directory-delete-word))
  ;; Tidy shadowed file names
  :hook (rfn-eshadow-update-overlay . vertico-directory-tidy))

(use-package savehist
  :init
  (savehist-mode))

;; A few more useful configurations...
(use-package emacs
  :init
  ;; Add prompt indicator to `completing-read-multiple'.
  ;; We display [CRM<separator>], e.g., [CRM,] if the separator is a comma.
  (defun crm-indicator (args)
    (cons (format "[CRM%s] %s"
                  (replace-regexp-in-string
                   "\\`\\[.*?]\\*\\|\\[.*?]\\*\\'" ""
                   crm-separator)
                  (car args))
          (cdr args)))
  (advice-add #'completing-read-multiple :filter-args #'crm-indicator)

  ;; Do not allow the cursor in the minibuffer prompt
  (setq minibuffer-prompt-properties
        '(read-only t cursor-intangible t face minibuffer-prompt))
  (add-hook 'minibuffer-setup-hook #'cursor-intangible-mode)

  ;; Emacs 28: Hide commands in M-x which do not work in the current mode.
  ;; Vertico commands are hidden in normal buffers.
  ;; (setq read-extended-command-predicate
  ;;       #'command-completion-default-include-p)

  ;; Enable recursive minibuffers
  (setq enable-recursive-minibuffers t))


;; `nerd-icons-icon-for-dir' 对 TRAMP 远程目录统一返回 `nf-cod-remote'，
;; 导致 consult/vertico 的远程目录候选显示 remote 图标而不是本地目录图标。
;; 远程目录按名称匹配本地目录图标；不做远端文件系统查询。
(defun my/nerd-icons-remote-dir-icon-a (orig dir &rest arg-overrides)
  "远程目录按名称显示普通文件夹图标，不使用统一的 remote 图标.
ORIG 是原函数，DIR 与 ARG-OVERRIDES 原样透传."
  (let* ((dir (or dir default-directory "/"))
         (remote-dir-p (or (file-remote-p dir)
                           (and (not (file-name-absolute-p dir))
                                (file-remote-p default-directory)))))
    (if remote-dir-p
        (let* ((dirname (file-name-base (directory-file-name dir)))
               (icon (nerd-icons-match-to-alist dirname nerd-icons-dir-icon-alist))
               (args (cdr icon)))
          (when arg-overrides
            (setq args (append (list (car args)) arg-overrides (cdr args))))
          (apply (car icon) args))
      (apply orig dir arg-overrides))))

(with-eval-after-load 'nerd-icons
  (unless (advice-member-p #'my/nerd-icons-remote-dir-icon-a
                           'nerd-icons-icon-for-dir)
    (advice-add 'nerd-icons-icon-for-dir :around
                #'my/nerd-icons-remote-dir-icon-a)))


(provide 'init-vertico)

;;; init-vertico.el ends here
