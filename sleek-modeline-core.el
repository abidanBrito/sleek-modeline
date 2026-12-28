;;; sleek-modeline-core.el --- Helper functions for sleek-modeline -*- lexical-binding: t; -*-

;; Copyright (C) 2025 Abidán Brito Clavijo
;; Author: Abidán Brito Clavijo <abidan.brito@gmail.com>
;; SPDX-License-Identifier: MIT

;;; Commentary:
;; Core functionality for the `sleek-modeline' package.  That includes functions,
;; customizable variables and face definitions.

;;; Code:

(require 'color)
(require 'cl-lib)

(defvar sleek-modeline--segment-registry nil
  "List of registered segment descriptors (plists).
Each entry is a plist with keys.
  :name       symbol - Unique segment identifier.
  :fn         symbol - Display function (returns string or nil).
  :side       `left' or `right'.
  :priority   integer - Lower means further left, on either side.  Segments are
              sorted ascending within their side.  Ignored if `:before' or
              `:after' is set.
  :before     symbol - Place it to the left of this segment (same side).
  :after      symbol - Place it to the right of this segment (same side).
  :separator  nil | t | STRING - nil: no separator; t: standard separator;
              string: literal separator.
  :separator-position
              `before', `after' or `both' - Where the separator goes.  Defaults
              to `after' on the left side and `before' on the right one.
  :condition  symbol - Variable that must be non-nil to display the segment.
  :on-enable  symbol - Function called when `sleek-modeline-mode' activates.
  :on-disable symbol - Function called when `sleek-modeline-mode' deactivates.")

(defvar sleek-modeline--side-has-output nil
  "Non-nil once a segment on the side being rendered has displayed.
Reset at the start of each side by `sleek-modeline--start-side'.")

(defvar sleek-modeline--face-retry-count 0
  "Number of consecutive deferred `sleek-modeline--update-faces' retries.")

(defconst sleek-modeline--face-retry-max 20
  "Maximum number of times to retry `sleek-modeline--update-faces'.")

(defvar-local sleek-modeline--modeline-hidden nil
  "Non-nil when `sleek-modeline' hid the mode-line in the current buffer.")

(defgroup sleek-modeline nil
  "Customization group for `sleek-modeline'."
  :group 'mode-line
  :prefix "sleek-modeline-")

(defgroup sleek-modeline-faces nil
  "Customization group for faces used by `sleek-modeline'."
  :group 'sleek-modeline
  :group 'faces)

(defcustom sleek-modeline-size 'small
  "Size of the mode-line.
This affects the visual height through the box property."
  :type '(choice
          (const :tag "small" small)
          (const :tag "medium" medium)
          (const :tag "large" large))
  :group 'sleek-modeline
  :set (lambda (symbol value)
         (set-default symbol value)
         ;; Only update if mode is currently active
         (when (and (boundp 'sleek-modeline-mode)
                    sleek-modeline-mode)
           (sleek-modeline--update-faces))))

(defcustom sleek-modeline-height nil
  "Custom height for the mode-line box property.
When nil, uses the value determined by `sleek-modeline-size'.
When set to a number, overrides the size setting."
  :type '(choice (const :tag "Use size setting" nil)
                 (integer :tag "Custom height"))
  :group 'sleek-modeline
  :set (lambda (symbol value)
         (set-default symbol value)
         ;; Only update if mode is currently active
         (when (and (boundp 'sleek-modeline-mode)
                    sleek-modeline-mode)
           (sleek-modeline--update-faces))))

(defcustom sleek-modeline-show-icons t
  "Whether to show nerd icons in the modeline.
Requires `nerd-icons' package to be installed."
  :type 'boolean
  :group 'sleek-modeline)

(defcustom sleek-modeline-separator " » "
  "Separator string used between segments in the mode-line."
  :type 'string
  :group 'sleek-modeline)

(defcustom sleek-modeline-trim-leading-separator t
  "Whether to omit the separator before the first visible segment of a side.
When non-nil, the leading separator of the leftmost segment is dropped, so a
side never starts with a dangling separator."
  :type 'boolean
  :group 'sleek-modeline)

(defcustom sleek-modeline-background nil
  "Custom background for the active mode-line.
If nil, derives from the `default' face background."
  :type '(choice (const :tag "Derive from default" nil)
                 color)
  :group 'sleek-modeline
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (and (boundp 'sleek-modeline-mode)
                    sleek-modeline-mode)
           (sleek-modeline--update-faces))))

(defcustom sleek-modeline-inactive-background nil
  "Custom background for inactive mode-lines.
If nil, derives a color halfway between the active mode-line background
and the `default' face background."
  :type '(choice (const :tag "Derive from active background" nil)
                 color)
  :group 'sleek-modeline
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (and (boundp 'sleek-modeline-mode)
                    sleek-modeline-mode)
           (sleek-modeline--update-faces))))

(defcustom sleek-modeline-hide-inactive nil
  "Whether to hide/blank the mode-line on unselected windows.
When non-nil, all segment are hidden and the bar blends into the buffer's
background on non-selected windows.  The bar keeps its height, so changing
focus never shifts the window layout."
  :type 'boolean
  :group 'sleek-modeline
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (and (boundp 'sleek-modeline-mode)
                    sleek-modeline-mode)
           (sleek-modeline--update-faces))))

(defcustom sleek-modeline-disabled-modes nil
  "List of major modes for which the mode-line is hidden entirely.
When the current buffer's major mode is, or derives from, any mode in
this list, `sleek-modeline' removes the mode-line for that buffer."
  :type '(repeat symbol)
  :group 'sleek-modeline
  :set (lambda (symbol value)
         (set-default symbol value)
         (when (and (boundp 'sleek-modeline-mode)
                    sleek-modeline-mode)
           (sleek-modeline--refresh-disabled-modes))))

(defface sleek-modeline-separator-face
  '((t (:inherit shadow)))
  "Face for the separator between segments in `sleek-modeline'."
  :group 'sleek-modeline-faces)

(defun sleek-modeline-register-segment (name &rest props)
  "Register a segment under NAME with the given PROPS plist.
If a segment with NAME already exists it is replaced.
See `sleek-modeline--segment-registry' for valid keys."
  (setq sleek-modeline--segment-registry
        (cons (append (list :name name) props)
              (seq-remove (lambda (s) (eq (plist-get s :name) name))
                          sleek-modeline--segment-registry))))

(defun sleek-modeline--get-height ()
  "Get mode-line height based on `sleek-modeline-size' or `sleek-modeline-height'.
Returns the box line-width value to use for the mode-line."
  (or sleek-modeline-height
      (pcase sleek-modeline-size
        ('small 1)
        ('medium 5)
        ('large 10))))

(defun sleek-modeline--schedule-face-retry ()
  "Re-run `sleek-modeline--update-faces' shortly on a timer.
Used when the `default' background is not yet a real colour, so the faces
cannot be derived.  Retries a bounded number of times to avoid looping
forever on frames that fail to realise a background."
  (when (< sleek-modeline--face-retry-count sleek-modeline--face-retry-max)
    (cl-incf sleek-modeline--face-retry-count)
    (run-with-idle-timer 0.15 nil #'sleek-modeline--update-faces)))

(defun sleek-modeline--update-faces ()
  "Update the mode-line faces.
The active modeline background is `sleek-modeline-background', or the `default'
face background darkened.  The inactive background is
`sleek-modeline-inactive-background', or a halfway blend of the active
and `default' backgrounds.  With `sleek-modeline-hide-inactive' it matches the
`default' background."
  (let* ((modeline-height (sleek-modeline--get-height))
         ;; NOTE(abi): `face-background' can return nil or unspecified-bg on
         ;;            terminal frames or before a theme has set the `default'
         ;;            face.
         (default-background (face-background 'default nil t))
         (raw-background (or sleek-modeline-background default-background)))

    (if (not (sleek-modeline--valid-color-p raw-background))
        (sleek-modeline--schedule-face-retry)
      (setq sleek-modeline--face-retry-count 0)
      (let* ((buffer-background (if (sleek-modeline--valid-color-p default-background)
                                    default-background
                                  raw-background))
             (modeline-background (if sleek-modeline-background
                                      raw-background
                                    (sleek-modeline--darken raw-background 0.30)))
             (modeline-inactive-background
              (cond
               (sleek-modeline-hide-inactive buffer-background)
               (sleek-modeline-inactive-background)
               (t (sleek-modeline--blend-colors modeline-background
                                                buffer-background 0.5)))))

        (when (facep 'mode-line)
          (set-face-attribute 'mode-line nil
                              :background modeline-background
                              :box `(:line-width ,modeline-height :color ,modeline-background)
                              :underline nil))

        (when (facep 'mode-line-active)
          (set-face-attribute 'mode-line-active nil
                              :background modeline-background
                              :box `(:line-width ,modeline-height :color ,modeline-background)
                              :underline nil))

        (when (facep 'mode-line-inactive)
          (set-face-attribute 'mode-line-inactive nil
                              :background modeline-inactive-background
                              :box `(:line-width ,modeline-height :color ,modeline-inactive-background)
                              :underline nil))
        (sleek-modeline--update-separator-face)
        (force-mode-line-update t)))))

(defun sleek-modeline--separator ()
  "Return the propertized segment separator."
  (propertize sleek-modeline-separator 'face 'sleek-modeline-separator-face))

(defun sleek-modeline--leading-separator-p ()
  "Return non-nil if the next segment should show its leading separator."
  (or (not sleek-modeline-trim-leading-separator)
      sleek-modeline--side-has-output))

(defun sleek-modeline--start-side ()
  "Mark the start of a mode-line side, before any segment gets rendered."
  (setq sleek-modeline--side-has-output nil))

(defun sleek-modeline--inactive-p ()
  "Return non-nil if the current mode-line is inactive."
  (not (mode-line-window-selected-p)))

(defun sleek-modeline--hide-inactive-p ()
  "Return non-nil when the current window's mode-line should be hidden/blanked."
  (and sleek-modeline-hide-inactive (sleek-modeline--inactive-p)))

(defun sleek-modeline--apply-disabled-mode ()
  "Hide or restore the mode-line in the current buffer.
Buffers whose major mode matches `sleek-modeline-disabled-modes' get a
buffer-local nil `mode-line-format'.  Buffers previously hid have it
removed so they fall back to the global format."
  (cond
   ((and sleek-modeline-disabled-modes
         (apply #'derived-mode-p sleek-modeline-disabled-modes))
    (setq-local mode-line-format nil)
    (setq sleek-modeline--modeline-hidden t))
   (sleek-modeline--modeline-hidden
    (kill-local-variable 'mode-line-format)
    (setq sleek-modeline--modeline-hidden nil))))

(defun sleek-modeline--refresh-disabled-modes ()
  "Re-evaluate `sleek-modeline-disabled-modes' across all live buffers."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (sleek-modeline--apply-disabled-mode)))
  (force-mode-line-update t))

(defun sleek-modeline--restore-disabled-modes ()
  "Restore the mode-line in every buffer `sleek-modeline' hid."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when sleek-modeline--modeline-hidden
        (kill-local-variable 'mode-line-format)
        (setq sleek-modeline--modeline-hidden nil))))
  (force-mode-line-update t))

(defun sleek-modeline--dim (str)
  "Return a copy of STR dimmed for an inactive mode-line.
Only the foreground colour is overlaid (with the `mode-line-inactive'
foreground).  The segment's own weight, slant, and size are preserved so that
it keeps the same width whether or not its window is selected."
  (let ((dimmed (copy-sequence str)))
    (add-face-text-property 0 (length dimmed)
                            (list :foreground
                                  (face-foreground 'mode-line-inactive nil t))
                            nil dimmed)
    dimmed))

(defun sleek-modeline--dim-background (face)
  "Return a dimmed version of FACE by blending its background."
  (let* ((bg (face-background face nil t))
         (inactive-bg (face-background 'mode-line-inactive nil t))
         (dimmed-bg (if (and bg inactive-bg)
                        (sleek-modeline--blend-colors bg inactive-bg 0.5)
                      inactive-bg)))
    `(:inherit ,face :background ,dimmed-bg)))

(defun sleek-modeline--dim-icon (icon)
  "Return ICON dimmed for inactive mode-line while preserving its foreground."
  (let* ((bg (face-background 'mode-line-inactive nil t))
         ;; derive a temporary face with blended background
         (dim-face (make-face 'sleek-modeline-temp-dim-face)))
    (set-face-attribute dim-face nil
                        :inherit (or (get-text-property 0 'face icon) 'default)
                        :background bg)
    (propertize icon 'face dim-face)))

(defun sleek-modeline--maybe-dim-or-hide (str hide-inactive)
  "Return STR, dimmed or hidden if inactive.
If HIDE-INACTIVE is non-nil, return nil when inactive."
  (cond
   ((not str) nil)
   ((sleek-modeline--inactive-p)
    (unless hide-inactive
      (sleek-modeline--dim str)))
   (t str)))

(defun sleek-modeline--valid-color-p (color)
  "Return non-nil if COLOR is a string that `color-name-to-rgb' can parse."
  (and (stringp color)
       (not (string-prefix-p "unspecified" color))
       (color-name-to-rgb color)))

(defun sleek-modeline--blend-colors (c1 c2 alpha)
  "Blend C1 toward C2 by ALPHA (0.0 = C2, 1.0 = C1).
Returns C1 unchanged when either color cannot be parsed."
  (let ((rgb1 (and (stringp c1) (color-name-to-rgb c1)))
        (rgb2 (and (stringp c2) (color-name-to-rgb c2))))
    (if (and rgb1 rgb2)
        (apply #'color-rgb-to-hex
               (cl-mapcar (lambda (a b) (+ (* alpha a) (* (- 1.0 alpha) b)))
                          rgb1 rgb2))
      (or c1 c2))))

(defun sleek-modeline--darken (color amount)
  "Darken COLOR by AMOUNT (0.0 = unchanged, 1.0 = black)."
  (sleek-modeline--blend-colors color "#000000" (- 1.0 amount)))

(defun sleek-modeline--update-separator-face ()
  "Set separator face to a dimmed version of the shadow face foreground."
  (let ((shadow-fg (face-foreground 'shadow nil t))
        (bg (face-background 'default nil t)))
    (when (and shadow-fg bg)
      (set-face-attribute 'sleek-modeline-separator-face nil
                          :foreground (sleek-modeline--blend-colors shadow-fg bg 0.5)))))

(provide 'sleek-modeline-core)
;;; sleek-modeline-core.el ends here
