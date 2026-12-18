;;; init-font.el --- Font configuration -*- lexical-binding: t; -*-

(provide 'init-font)

(defvar my/font-global-applied nil
  "是否已应用过全局默认字体设置。")

(defun my-load-font (&optional frame)
  "按配置设置字体；FRAME 非 nil 时只修改该 frame，nil 时设置全局默认。"
  (interactive)
  (when (and (null frame) (display-graphic-p))
    (setq my/font-global-applied t))
  ;; `font-family-list' 单次调用约 6-8ms，函数内多处判断复用同一份结果。
  (let ((font-families (and (display-graphic-p frame)
                            (font-family-list frame))))
    ;; (pcase system-type
    ;;   ;; font for windows
    ;;   ('windows-nt
    ;;    (set-face-attribute 'default nil :family "Cascadia Mono" :foundry "outline" :slant 'normal :weight 'normal :height 128 :width 'normal))
    ;;   ;; font linux
    ;;   ('gnu/linux
    ;;    (set-face-attribute 'default nil :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 120 :width 'normal)))

    ;; set faces font equal to `default' face
    (when (display-graphic-p frame)
      (cond
       ;; 4k + arch + (or wsl linux-vm)
       ((and my/linux-p (or my/wsl-p my/linux-vm-p) my/arch-p (my/4k-p))
        (set-face-attribute 'default frame :family "Cascadia Code" :foundry "ADBO" :slant 'normal :weight 'normal :height 233 :width 'normal)

        (dolist (charset '(kana han symbol cjk-misc bopomofo))
          (set-fontset-font (frame-parameter frame 'font) charset
                            (font-spec :family "Microsoft YaHei" :height 233 :width 'normal :weight 'normal)))

        ;; (dolist (charset '(kana han symbol cjk-misc bopomofo))
        ;;   (set-fontset-font (frame-parameter nil 'font) charset
        ;;                     (font-spec :family "WenQuanYi Micro Hei Mono" :height 128 :width 'normal :weight 'normal)))
        )
       ;; wsl + arch linux + (or wsl linux-vm) + not 4k
       ((and my/linux-p (or my/wsl-p my/linux-vm-p) my/arch-p (not (my/4k-p)))
        (set-face-attribute 'default frame :family "Cascadia Code" :foundry "ADBO" :slant 'normal :weight 'normal :height 128 :width 'normal)

        (dolist (charset '(kana han symbol cjk-misc bopomofo))
          (set-fontset-font (frame-parameter frame 'font) charset
                            (font-spec :family "Microsoft YaHei" :height 128 :width 'normal :weight 'normal)))

        ;; (dolist (charset '(kana han symbol cjk-misc bopomofo))
        ;;   (set-fontset-font (frame-parameter nil 'font) charset
        ;;                     (font-spec :family "WenQuanYi Micro Hei Mono" :height 128 :width 'normal :weight 'normal)))
        ) ;;  `中文测试好天气' `中文测试'

       ;; wsl ,`windows-sub-linux' + linux-vm
       ((and my/linux-p (or my/wsl-p my/linux-vm-p))
        ;; (set-face-attribute 'default nil :family "CaskaydiaCove Nerd Font" :foundry "outline" :slant 'normal :weight 'normal :height 128 :width 'normal)
        (set-face-attribute 'default frame :family "Cascadia Code" :foundry "outline" :slant 'normal :weight 'normal :height 128 :width 'normal)
        ;; (set-face-attribute 'default nil :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'semi-bold :height 128 :width 'normal)
        )

       ;; windows
       (my/windows-p
        (set-face-attribute 'default frame :family "Cascadia Code" :foundry "outline" :slant 'normal :weight 'normal :height 128 :width 'normal))

       ;; ** linux + 4k + gnome
       ((and my/linux-p (my/4k-p) (string= (getenv "DESKTOP_SESSION") "gnome"))
        (set-face-attribute 'default frame :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 128 :width 'normal))

       ;; ** linux + 4k + cinnamon
       ((and my/linux-p (my/4k-p) (string= (getenv "DESKTOP_SESSION") "cinnamon"))
        (set-face-attribute 'default frame :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 120 :width 'normal))
       ;; ** linux + 4k + lxqt + wayland
       ((and my/linux-p (my/4k-p) (string= (getenv "DESKTOP_SESSION") "lxqt-wayland"))
        (set-face-attribute 'default frame :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 120 :width 'normal))

       ;; hyprland
       ((and my/linux-p  (my/4k-p) (string= (getenv "DESKTOP_SESSION") "hyprland") (featurep 'pgtk))
        (set-face-attribute 'default frame :family "Cascadia Code" :foundry "ADBO" :slant 'normal :weight 'normal :height 128 :width 'normal))

       ;; ;; ** linux + 4k + gnome + daemon
       ((and my/linux-p (my/4k-p) (null (getenv "DESKTOP_SESSION")) (daemonp))
        (set-face-attribute 'default frame :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 128 :width 'normal))
       ;; linux + 4k
       ;; ** linux + 4k + not gnome (eg: qtile)
       ((and my/linux-p (my/4k-p))
        (set-face-attribute 'default frame :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 85 :width 'normal))

       ;; font linux
       (my/linux-p
        (cond
         ((member "Cascadia Code" font-families)
          (set-face-attribute 'default frame :family "Cascadia Code" :foundry "outline" :slant 'normal :weight 'normal :height 130  :width 'normal)
          (dolist (charset '(kana han symbol cjk-misc bopomofo))
            (set-fontset-font (frame-parameter frame 'font) charset
                              (font-spec :family "文泉驿等宽微米黑" :height 150 :width 'normal :weight 'normal)))
          )
         ((member "Source Code Pro" font-families)
          (set-face-attribute 'default frame :family "Source Code Pro" :foundry "ADBO" :slant 'normal :weight 'normal :height 120 :width 'normal))
         ((member "Ubuntu Mono" font-families)
          (set-face-attribute 'default frame :family "Ubuntu Mono" :foundry "ADBO" :slant 'normal :weight 'normal :height 138 :width 'normal)))
        )
       )

      (set-face-attribute 'mode-line frame
                          :family (face-attribute 'default :family frame)
                          :height (face-attribute 'default :height frame)))


    ;; set emoji font
    (when (member "Segoe UI Emoji" font-families)
      (set-fontset-font
       t 'symbol (font-spec :family "Segoe UI Emoji") frame 'prepend)
      ;; 有效 work
      (set-fontset-font
       t 'emoji (font-spec :family "Segoe UI Emoji") frame 'prepend)
      )

    ;; (when (member "Noto Color Emoji" (font-family-list))
    ;;   (set-fontset-font
    ;;    t 'symbol (font-spec :family "Noto Color Emoji") nil 'prepend)
    ;;   ;; not work
    ;;   (set-fontset-font
    ;;    t 'emoji (font-spec :family "Noto Color Emoji") nil 'prepend)

    ;;   )

    ))

(defun my-load-font-after-make-frame-h ()
  "新 frame 创建后应用字体；首个图形 frame 先应用全局默认。"
  (let ((frame (selected-frame)))
    (if (and (display-graphic-p frame)
             (not my/font-global-applied))
        (my-load-font nil)
      (my-load-font frame))))


;; (if (daemonp)
;;     (add-hook 'after-make-frame-functions
;;               (lambda (frame)
;;                 (my-load-font)))
;;   (my-load-font))

;; 终端启动的非 daemon Emacs 也可通过 `emacsclient -c' 创建图形 frame。
;; 首个图形 frame 应用全局默认字体，之后的新 frame 只修改该 frame，避免不同
;; DPI 的客户端改变已有 frame 字号。启动字体在 Doom 主题/字体初始化完成后统一
;; 应用；不挂 `my/startup-hook'，因为非 Doom 分支会在每个新 frame 重跑它，
;; 导致与下面的 frame 钩子重复枚举字体。
(add-hook 'server-after-make-frame-hook #'my-load-font-after-make-frame-h)
(if (featurep 'doom)
    (add-hook 'doom-after-init-hook #'my-load-font)
  (add-hook 'after-init-hook #'my-load-font))

(defun my/set-font-4k ()
  (interactive)
  (set-face-attribute 'default nil :family "Cascadia Code" :foundry "outline" :slant 'normal :weight 'normal :height 128 :width 'normal)
  (set-face-attribute 'mode-line nil :family "Cascadia Code" :foundry "outline" :slant 'normal :weight 'normal :height 128 :width 'normal)
  (dolist (charset '(kana han symbol cjk-misc bopomofo))
    (set-fontset-font (frame-parameter nil 'font) charset
                      (font-spec :family "Microsoft YaHei" :height 233 :width 'normal :weight 'normal))))

(when (featurep 'straight)
  (straight-use-package 'mixed-pitch))

(use-package mixed-pitch
  ;; :straight t
  :commands (mixed-pitch-mode)
  :config
  (setq mixed-pitch-variable-pitch-cursor nil))

(use-package init-cnfonts)
