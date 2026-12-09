;;; sleek-modeline.el --- Highly configurable, segment-based mode-line -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Abidán Brito Clavijo

;; Author: Abidán Brito Clavijo <abidan.brito@gmail.com>
;; Version: 1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: mode-line, faces
;; URL: https://github.com/abidanBrito/sleek-modeline
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; A highly configurable, segment-based replacement for the default
;; Emacs mode-line.  It is composed of independent segments: buffer
;; name, major mode, version control, diagnostics, LSP, project,
;; encoding, line endings and more.
;;
;; The default segments are fixed and modelled after what most modern
;; editors show.  Each segment can be toggled, configured, reordered or
;; replaced.  You can also register your own with
;; `sleek-modeline-register-segment'.
;;
;; Enable it with `sleek-modeline-mode'.

;;; Code:

(require 'sleek-modeline-core)
(require 'sleek-modeline-buffer)
(require 'sleek-modeline-major-mode)
(require 'sleek-modeline-modal)
(require 'sleek-modeline-line-ending)
(require 'sleek-modeline-encoding)
(require 'sleek-modeline-vc)


;; NOTE(abi): these gate lazy loading of their modules, so they live here.
(defcustom sleek-modeline-enable-diagnostics t
  "Whether to show the diagnostics segment.
Toggle `sleek-modeline-mode' after changing it."
  :type 'boolean
  :group 'sleek-modeline)

(defcustom sleek-modeline-enable-project t
  "Whether to show the project name segment.
Toggle `sleek-modeline-mode' after changing it.
Supports `projectile' and the built-in `project.el', preferring
projectile when both are active."
  :type 'boolean
  :group 'sleek-modeline)

(defcustom sleek-modeline-enable-lsp t
  "Whether to show the LSP segment.
Toggle `sleek-modeline-mode' after changing it.
Supports `eglot' and `lsp-mode' backends."
  :type 'boolean
  :group 'sleek-modeline)

(defcustom sleek-modeline-edge-padding 2
  "Number of spaces at the left and right edges of the mode-line."
  :type 'integer
  :group 'sleek-modeline)

(defcustom sleek-modeline-suppress-default-mouse t
  "Whether to suppress Emacs' default mode-line mouse behavior.
When non-nil, the stock mouse actions on bare mode-line areas
and their echo area hints are disabled.  Only the mouse events
explicitly assigned by `sleek-modeline' segments remain active."
  :type 'boolean
  :group 'sleek-modeline)

(defvar sleek-modeline--saved-modeline-attrs nil
  "Saved `mode-line' face attributes before sleek-modeline modified them.")

(defvar sleek-modeline--saved-modeline-active-attrs nil
  "Saved `mode-line-active' face attributes before sleek-modeline modified them.")

(defvar sleek-modeline--saved-modeline-inactive-attrs nil
  "Saved `mode-line-inactive' face attributes before sleek-modeline modified them.")

(defvar sleek-modeline--default-mouse-events
  '([mode-line mouse-1]
    [mode-line mouse-2]
    [mode-line mouse-3])
  "Mode-line mouse events whose default global bindings are suppressed.
Deliberately excludes `down-mouse-1', which is bound to
`mouse-drag-mode-line' and is what lets the user resize a window by
dragging its mode-line (the divider between stacked windows).
Suppressing it would break drag-to-resize.")

(defvar sleek-modeline--saved-mouse-bindings nil
  "Alist of (EVENT . BINDING) saved before suppressing default mouse events.")

(defvar sleek-modeline--saved-default-help-echo 'unset
  "Storage for the value of variable `mode-line-default-help-echo'.")

(defvar sleek-modeline-format nil
  "The sleek mode-line format.  Built by `sleek-modeline--build-format'.")

(defvar sleek-modeline--default-mode-line mode-line-format
  "Storage for the default `mode-line-format'.")

(defun sleek-modeline--segment-eval-form (segment)
  "Return an (:eval ...) mode-line form for segment SEGMENT."
  (let* ((fn (plist-get segment :fn))
         (side (plist-get segment :side))
         (separator (plist-get segment :separator))
         (separator-position (or (plist-get segment :separator-position)
                                 (if (eq side 'right) 'before 'after)))
         (condition (plist-get segment :condition))
         (core (if separator
                   (let* ((separator-form (if (eq separator t)
                                              '(sleek-modeline--separator)
                                            separator))
                          (segment-prefix (when (memq separator-position '(before both))
                                            `(when (sleek-modeline--leading-separator-p)
                                               ,separator-form)))
                          (segment-suffix (when (memq separator-position '(after both))
                                            separator-form)))
                     `(when-let* ((segment-label (,fn)))
                        (prog1 (concat ,segment-prefix segment-label ,segment-suffix)
                          (setq sleek-modeline--side-has-output t))))
                 `(when-let* ((segment-label (,fn)))
                    (setq sleek-modeline--side-has-output t)
                    segment-label)))
         (guarded-core (if condition `(when ,condition ,core) core)))
    `(:eval (unless (sleek-modeline--hide-inactive-p) ,guarded-core))))

(defun sleek-modeline--insert-segment (segment segments)
  "Insert SEGMENT into SEGMENTS, next to the one it's relative to.
Add it at the end if there's no such segment."
  (let* ((before (plist-get segment :before))
         (target (or before (plist-get segment :after)))
         (names (mapcar (lambda (s) (plist-get s :name)) segments))
         (index (seq-position names target))
         (position (cond ((null index) (length segments))
                         (before index)
                         (t (1+ index)))))
    (append (seq-take segments position)
            (list segment)
            (seq-drop segments position))))

(defun sleek-modeline--side-segments (side)
  "Return the segments on SIDE, in display order.
Sort them by `:priority', then insert the ones with `:before' or `:after'."
  (let* ((segments (seq-filter (lambda (s) (eq (plist-get s :side) side))
                               sleek-modeline--segment-registry))
         (relative (seq-filter (lambda (s)
                                 (or (plist-get s :before) (plist-get s :after)))
                               segments))
         (ordered (sort (seq-difference segments relative)
                        (lambda (a b)
                          (< (plist-get a :priority) (plist-get b :priority))))))
    (dolist (segment (reverse relative))
      (setq ordered (sleek-modeline--insert-segment segment ordered)))
    ordered))

(defun sleek-modeline--build-format ()
  "Rebuild `sleek-modeline-format' from the segment registry."
  (let ((left (sleek-modeline--side-segments 'left))
        (right (sleek-modeline--side-segments 'right)))
    (setq sleek-modeline-format
          `("%e"
            (:eval (unless (sleek-modeline--hide-inactive-p)
                     (make-string sleek-modeline-edge-padding ?\s)))
            (:eval (sleek-modeline--start-side))
            ,@(mapcar #'sleek-modeline--segment-eval-form left)
            mode-line-format-right-align
            (:eval (sleek-modeline--start-side))
            ,@(mapcar #'sleek-modeline--segment-eval-form right)
            (:eval (unless (sleek-modeline--hide-inactive-p)
                     (make-string sleek-modeline-edge-padding ?\s)))))))

(defun sleek-modeline--suppress-default-mouse ()
  "Disable Emacs' default mode-line mouse actions and echo area hints.
Saves the prior global bindings and variable `mode-line-default-help-echo'
so that they can be restored by `sleek-modeline--restore-default-mouse'."
  (setq sleek-modeline--saved-mouse-bindings
        (mapcar (lambda (event)
                  (cons event (lookup-key global-map event)))
                sleek-modeline--default-mouse-events))
  (dolist (event sleek-modeline--default-mouse-events)
    (define-key global-map event #'ignore))
  (setq sleek-modeline--saved-default-help-echo mode-line-default-help-echo)
  (setq mode-line-default-help-echo nil))

(defun sleek-modeline--restore-default-mouse ()
  "Restore the default mode-line mouse bindings and echo area hints."
  (dolist (entry sleek-modeline--saved-mouse-bindings)
    (define-key global-map (car entry) (cdr entry)))
  (setq sleek-modeline--saved-mouse-bindings nil)
  (unless (eq sleek-modeline--saved-default-help-echo 'unset)
    (setq mode-line-default-help-echo sleek-modeline--saved-default-help-echo)
    (setq sleek-modeline--saved-default-help-echo 'unset)))

(defun sleek-modeline--after-theme-change (&rest _)
  "Update faces after theme change."
  (run-with-timer 0.1 nil #'sleek-modeline--update-faces))

(defun sleek-modeline--real-frame-p (frame)
  "Return non-nil when FRAME is a real (non-daemon-initial) frame.
The daemon creates an invisible stub frame associated with the special
terminal named \"initial_terminal\".  That frame reports `framep' as t
and `frame-visible-p' as t, so those predicates cannot distinguish it
from a real TTY frame.  We match its terminal name directly, matching
the approach used inside Emacs' own `debug.el'.  Nil FRAME means the
selected frame."
  (let ((f (or frame (selected-frame))))
    (and (frame-live-p f)
         (not (string-equal (terminal-name (frame-terminal f))
                            "initial_terminal")))))

(defun sleek-modeline--graphical-frame-exists-p ()
  "Return non-nil when at least one real client frame exists.
A \"real\" frame is either graphical or a TTY, excluding the daemon's
initial invisible stub."
  (and (not noninteractive)
       (cl-some #'sleek-modeline--real-frame-p (frame-list))))

(defun sleek-modeline--deferred-face-update (&optional frame)
  "Recompute mode-line faces once a real client frame is available.
Designed to be hung on `server-after-make-frame-hook' and
`after-make-frame-functions'.  Runs a single face update in the
context of FRAME (or the selected frame) on an idle timer so that
face realisation on the new frame has a chance to complete before
we read `(face-background \\='default ...)'."
  (when (and (bound-and-true-p sleek-modeline-mode)
             (sleek-modeline--real-frame-p frame))
    (remove-hook 'server-after-make-frame-hook
                 #'sleek-modeline--deferred-face-update)
    (remove-hook 'after-make-frame-functions
                 #'sleek-modeline--deferred-face-update)

    ;; NOTE(abi): defer to the next idle moment so the new frame is fully
    ;;            realised (theme applied, `default' background set).  Otherwise
    ;;            `face-background' may still return the daemon initial frame's
    ;;            pre-theme colour.
    (let ((target-frame (or frame (selected-frame))))
      (run-with-idle-timer
       0 nil
       (lambda ()
         (when (frame-live-p target-frame)
           (with-selected-frame target-frame
             (sleek-modeline--update-faces))))))))

;;;###autoload
(define-minor-mode sleek-modeline-mode
  "Toggle sleek modeline on and off."
  :global t
  :group 'sleek-modeline
  (if sleek-modeline-mode
      (progn
        ;; Load optional modules so they self-register before building the format
        (when sleek-modeline-enable-diagnostics
          (require 'sleek-modeline-diagnostics nil t))
        (when sleek-modeline-enable-project
          (require 'sleek-modeline-project nil t))
        (when sleek-modeline-enable-lsp
          (require 'sleek-modeline-lsp nil t))

        ;; Build the format from the segment registry
        (sleek-modeline--build-format)

        ;; Save original format & face attributes
        (unless (equal (default-value 'mode-line-format) sleek-modeline-format)
          (setq sleek-modeline--default-mode-line
                (default-value 'mode-line-format))

          (setq sleek-modeline--saved-modeline-attrs
                (list :background (face-attribute 'mode-line :background nil t)
                      :box (face-attribute 'mode-line :box nil t)
                      :underline (face-attribute 'mode-line :underline nil t)
                      :overline (face-attribute 'mode-line :overline nil t)))

          (when (facep 'mode-line-active)
            (setq sleek-modeline--saved-modeline-active-attrs
                  (list :background (face-attribute 'mode-line-active :background nil t)
                        :box (face-attribute 'mode-line-active :box nil t)
                        :underline (face-attribute 'mode-line-active :underline nil t)
                        :overline (face-attribute 'mode-line-active :overline nil t))))

          (setq sleek-modeline--saved-modeline-inactive-attrs
                (list :background (face-attribute 'mode-line-inactive :background nil t)
                      :box (face-attribute 'mode-line-inactive :box nil t)
                      :underline (face-attribute 'mode-line-inactive :underline nil t)
                      :overline (face-attribute 'mode-line-inactive :overline nil t))))

        ;; Apply `sleek-modeline' format
        (setq-default mode-line-format sleek-modeline-format)

        ;; Suppress Emacs' default mode-line mouse actions
        (when sleek-modeline-suppress-default-mouse
          (sleek-modeline--suppress-default-mouse))

        ;; Hide the mode-line in user-listed major modes
        (add-hook 'after-change-major-mode-hook
                  #'sleek-modeline--apply-disabled-mode)
        (sleek-modeline--refresh-disabled-modes)

        ;; Update faces after a theme change
        (advice-add 'load-theme :after #'sleek-modeline--after-theme-change)
        (advice-add 'enable-theme :after #'sleek-modeline--after-theme-change)

        ;; Activate registered segments
        (dolist (segment sleek-modeline--segment-registry)
          (let ((condition (plist-get segment :condition))
                (on-enable (plist-get segment :on-enable)))
            (when (and on-enable
                       (or (null condition) (symbol-value condition)))
              (funcall on-enable))))

        ;; Update faces now if a real (non-daemon-initial) frame exists,
        ;; otherwise defer the first update until a client frame shows up
        ;;
        ;; IMPORTANT(abi): this fixes a daemon-startup colour bug where faces were
        ;;                 computed against the initial frame's unthemed `default'
        ;;                 background, leaving the wrong face until a server restart.
        (if (sleek-modeline--graphical-frame-exists-p)
            (sleek-modeline--update-faces)
          (add-hook 'server-after-make-frame-hook
                    #'sleek-modeline--deferred-face-update)
          (add-hook 'after-make-frame-functions
                    #'sleek-modeline--deferred-face-update)))

    ;; Restore original format, faces & mouse behaviour
    (setq-default mode-line-format sleek-modeline--default-mode-line)

    (remove-hook 'after-change-major-mode-hook
                 #'sleek-modeline--apply-disabled-mode)
    (sleek-modeline--restore-disabled-modes)

    (sleek-modeline--restore-default-mouse)

    (when sleek-modeline--saved-modeline-attrs
      (apply #'set-face-attribute 'mode-line nil
             sleek-modeline--saved-modeline-attrs))

    (when sleek-modeline--saved-modeline-active-attrs
      (apply #'set-face-attribute 'mode-line-active nil
             sleek-modeline--saved-modeline-active-attrs))

    (when sleek-modeline--saved-modeline-inactive-attrs
      (apply #'set-face-attribute 'mode-line-inactive nil
             sleek-modeline--saved-modeline-inactive-attrs))

    ;; Remove hooks and advices added by sleek-modeline
    (remove-hook 'server-after-make-frame-hook
                 #'sleek-modeline--deferred-face-update)
    (remove-hook 'after-make-frame-functions
                 #'sleek-modeline--deferred-face-update)

    (advice-remove 'load-theme #'sleek-modeline--after-theme-change)
    (advice-remove 'enable-theme #'sleek-modeline--after-theme-change)

    ;; Deactivate registered segments
    (dolist (segment sleek-modeline--segment-registry)
      (let ((condition (plist-get segment :condition))
            (on-disable (plist-get segment :on-disable)))
        (when (and on-disable
                   (or (null condition) (symbol-value condition)))
          (funcall on-disable)))))

  (force-mode-line-update t))

;;;###autoload
(defun sleek-modeline-refresh ()
  "Rebuild the mode-line from the segment registry.
Recompute `sleek-modeline-format' and reapply it so that segments
registered, removed, or reprioritised since `sleek-modeline-mode' was
enabled take effect without having to toggle the mode off and on.

Note that this only recomputes the format; a segment that installs
hooks through its `:on-enable' handler must still be wired up by enabling
the mode.  Does nothing unless `sleek-modeline-mode' is active."
  (interactive)
  (if (not sleek-modeline-mode)
      (when (called-interactively-p 'interactive)
        (message "sleek-modeline-mode is not enabled"))
    (sleek-modeline--build-format)
    (setq-default mode-line-format sleek-modeline-format)
    (force-mode-line-update t)))

(provide 'sleek-modeline)
;;; sleek-modeline.el ends here
