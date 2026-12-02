;; -*- coding: utf-8; -*-


(defun my/window-list-visible-frames ()
  (apply #'append (mapcar (lambda (frame) (window-list frame)) (visible-frame-list))))

(use-package ace-window
  :init
  (setq aw-scope 'global)

  (defun my/ace-window (&optional arg)
    "fix ace-window error which need manually select window when only two window exits at terminal"
    (interactive "P")
    (if my/doom-p
        (call-interactively #'ace-window)
      (if (<= (length (my/window-list-visible-frames)) 3)
	  (if (equal (length (visible-frame-list)) 1)
	      (call-interactively #'other-window)
	    (call-interactively #'ace-window))

        (call-interactively #'ace-window)))
    )
  :commands (ace-window)
  :bind (("M-o" . my/ace-window)  ; 1) C-u M-o swap 2) C-u C-u M-o delete
         ("M-O" . ace-swap-window)
         ("M-D" . ace-delete-window))
  :config
  ;;=== window labels
  ;; default is 0 1 ... 9
  (setq aw-keys '(?a ?s ?d ?f ?g ?h ?k ?l))

  (setq aw-background nil)

  (defvar aw-dispatch-alist
    '((?x aw-delete-window "Delete Window")
      (?m aw-swap-window "Swap Windows")
      (?M aw-move-window "Move Window")
      (?c aw-copy-window "Copy Window")
      (?j aw-switch-buffer-in-window "Select Buffer")
      (?n aw-flip-window)
      (?u aw-switch-buffer-other-window "Switch Buffer Other Window")
      (?c aw-split-window-fair "Split Fair Window")
      (?v aw-split-window-vert "Split Vert Window")
      (?b aw-split-window-horz "Split Horz Window")
      (?o delete-other-windows "Delete Other Windows")
      (?? aw-show-dispatch-help))
    "List of actions for `aw-dispatch-default'.")

  (custom-set-faces
   '(aw-leading-char-face ((t (:foreground "white" :background "red"
                               :weight bold :height 2.0 :box (:line-width 5 :color "red"))))))

  ;; pdf-tools 的 pdf-view-roll-minor-mode 把每页显示成一个带
  ;; `display' 图片属性的 overlay；EAF 则用 reparent 的 Qt 窗口覆盖
  ;; 整个正文区域。ace-window 默认把标签写进 buffer 文本，在这两种
  ;; 窗口里会被页图 / Qt 窗口遮住。这里只对这两类窗口改用 posframe
  ;; 子框架显示标签，普通 buffer 保持原来的 overlay 行为。
  (when (and (require 'posframe nil t)
             (require 'ace-window-posframe nil t))
    (defun my/aw-posframe-poshandler-window-top-left (info)
      "把 posframe 放在窗口正文区左上角。"
      (let ((edges (window-inside-pixel-edges (plist-get info :parent-window))))
        (cons (car edges) (cadr edges))))

    (setq aw-posframe-position-handler
          #'my/aw-posframe-poshandler-window-top-left)

    (defun my/aw-lead-overlay (path leaf)
      "在 PDF/EAF 窗口用 posframe 显示标签，其余窗口保持原 overlay 行为。"
      (let* ((window (cdr leaf))
             (buffer (window-buffer window)))
        (if (and (display-graphic-p (window-frame window))
                 (posframe-workable-p)
                 (with-current-buffer buffer
                   (or (derived-mode-p 'pdf-view-mode)
                       (derived-mode-p 'eaf-mode))))
            (aw--lead-overlay-posframe path leaf)
          (aw--lead-overlay path leaf))))

    (defun my/aw-remove-leading-chars ()
      "同时清理普通 overlay 与 posframe 两种标签。"
      (aw--remove-leading-chars)
      (aw--remove-leading-chars-posframe))

    (setq aw--lead-overlay-fn #'my/aw-lead-overlay)
    (setq aw--remove-leading-chars-fn #'my/aw-remove-leading-chars))

  (defun my/ace-window--not-ignore-treemacs-mode-help-fn ()
    "delete treemacs-mode from `aw-ignored-buffers'"
    (setq aw-ignored-buffers (delq 'treemacs-mode aw-ignored-buffers)))

  ;; (add-hook 'treemacs-mode-hook #'my/ace-window--not-ignore-treemacs-mode-help-fn)  
  ;; (add-hook 'ace-window-mode-hook #'my/ace-window--not-ignore-treemacs-mode-help-fn)  
  )

(with-eval-after-load 'ace-window
  (with-eval-after-load 'treemacs-compatibility
    (my/ace-window--not-ignore-treemacs-mode-help-fn)))

(with-eval-after-load 'treemacs-compatibility
  (with-eval-after-load 'ace-window
    (my/ace-window--not-ignore-treemacs-mode-help-fn)))

;; (global-unset-key (kbd "M-o"))
;; (global-set-key (kbd "M-o") 'ace-window)

(provide 'init-ace-window)
