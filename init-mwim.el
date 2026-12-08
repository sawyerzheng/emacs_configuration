(use-package mwim
  :bind (
         ("M-m" . my/mwim-begin-end-jump)
         ("M-M" . mwim-end))
  :config
  (defun my/mwim--evil-safe-position (pos)
    "Return POS, clamped when Evil normal state cannot rest there.

In Evil normal state, `evil-normal-post-command' calls
`evil-adjust-cursor', which moves point back one character when it
is at EOL and `evil-move-beyond-eol' is nil.  Such an EOL can
never be a stable stop, so `mwim-move-to-next-position' would
bounce between EOL and EOL-1 forever -- notably on lines with
trailing whitespace, where `mwim-code-end' returns EOL-1.  Clamp
EOL to the last character position in that case.  When Evil is not
available, or point may move beyond EOL, return POS unchanged."
    (if (and pos
             (bound-and-true-p evil-mode)
             (fboundp 'evil-normal-state-p)
             (evil-normal-state-p)
             (not (bound-and-true-p evil-move-beyond-eol))
             (save-excursion
               (goto-char pos)
               (and (eolp) (not (bolp)))))
        (1- pos)
      pos))

  (defun my/mwim--ignore-args-and-return (value &rest _)
    "Return VALUE, ignoring any arguments."
    value)

  (defun my/mwim-begin-end-jump (&optional arg)
    (interactive "^P")
    (let ((positions '(
                       mwim-block-beginning
                       mwim-block-end

                       mwim-code-beginning
                       mwim-line-beginning
                       mwim-comment-beginning
                       mwim-code-end
                       mwim-line-end)))
      ;; No lambda closures here: this file is loaded without lexical
      ;; binding, so `apply-partially' captures each position instead.
      (mwim-move-to-next-position
       (mapcar (lambda (fn)
                 (apply-partially
                  #'my/mwim--ignore-args-and-return
                  (my/mwim--evil-safe-position (funcall fn))))
               (if arg
                   (reverse positions)
                 positions)))))
  ;; disable M-m in lispy-mode
  (with-eval-after-load 'lispy
    (define-key lispy-mode-map (kbd "M-m") nil)))


(provide 'init-mwim)
