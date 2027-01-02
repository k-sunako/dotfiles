;;; bibliography.el --- Personal bibliography utilities -*- lexical-binding: t; -*-

;;; Commentary:
;; Google Books and Papers PDF import, citekey rekeying, and bibliography/PDF helpers.

;;; Code:

(require 'bibtex)
(require 'json)
(require 'parsebib)
(require 'seq)
(require 'subr-x)
(require 'url)
(require 'url-util)
(require 'xml)
(require 's)
(require 'f)

(defvar ks/google-books-api-file
  "~/myspace/Secret/dotfiles-secret/google-api.el"
  "Emacs Lisp file that sets `google-books-api-key'.")

(defvar google-books-api-key nil
  "Google Books API key, loaded from `ks/google-books-api-file'.")

(defvar ks/google-books-bibliography
  "~/myspace/Bibliography/references.bib"
  "BibTeX file to which selected Google Books records are appended.")

(defun ks/google-books--api-key ()
  "Load the secret file and return `google-books-api-key'."
  (unless (file-readable-p ks/google-books-api-file)
    (user-error "Google Books API file not found: %s"
                ks/google-books-api-file))
  ;; 信頼できる自分のローカル Emacs Lisp ファイルを読み込む。
  (load ks/google-books-api-file nil t)
  (unless (and (stringp google-books-api-key)
               (not (string-empty-p google-books-api-key)))
    (user-error "No valid `google-books-api-key' in %s"
                ks/google-books-api-file))
  google-books-api-key)

(defun ks/google-books--search (query)
  "Search Google Books with QUERY and return the volume list."
  (let* ((url (format "https://www.googleapis.com/books/v1/volumes?q=%s&maxResults=20&key=%s"
                      (url-hexify-string query)
                      (url-hexify-string (ks/google-books--api-key))))
         (response (url-retrieve-synchronously url t t 20)))
    (unless response
      (user-error "Google Books API did not respond"))
    (unwind-protect
        (with-current-buffer response
          (goto-char (point-min))
          (unless (re-search-forward "\r?\n\r?\n" nil t)
            (user-error "Could not find the Google Books API response body"))
          (let* ((json (json-parse-buffer :object-type 'alist
                                          :array-type 'list
                                          :null-object nil
                                          :false-object nil))
                 (error-data (alist-get 'error json)))
            (when error-data
              (user-error "Google Books API error: %s"
                          (or (alist-get 'message error-data)
                              "unknown error")))
            (alist-get 'items json)))
      (kill-buffer response))))

(defun ks/google-books--display (item)
  "Return a minibuffer label for Google Books ITEM."
  (let* ((info (alist-get 'volumeInfo item))
         (title (or (alist-get 'title info) "(タイトルなし)"))
         (authors (alist-get 'authors info))
         (author-text (if authors
                          (string-join authors ", ")
                        "著者不明"))
         (publisher (or (alist-get 'publisher info) "出版社不明"))
         (date (or (alist-get 'publishedDate info) "年不明"))
         (isbn (or (ks/google-books--isbn info "ISBN_13")
                   (ks/google-books--isbn info "ISBN_10")
                   "ISBN不明"))
         (id (or (alist-get 'id item) "")))
    (format "%s — %s — %s, %s — %s [%s]"
            title author-text publisher date isbn id)))

(defun ks/google-books--isbn (info type)
  "Return TYPE ISBN from Google Books volume INFO, or nil."
  (seq-some
   (lambda (identifier)
     (when (equal (alist-get 'type identifier) type)
       (alist-get 'identifier identifier)))
   (alist-get 'industryIdentifiers info)))

(defun ks/google-books--normalize-isbn (isbn)
  "Return ISBN with punctuation and spaces removed."
  (upcase (replace-regexp-in-string "[^0-9Xx]" "" (or isbn ""))))

(defun ks/google-books--isbn13-check-digit (first-twelve)
  "Return the ISBN-13 check digit for FIRST-TWELVE digits."
  (let ((sum 0))
    (dotimes (i 12)
      (setq sum (+ sum (* (- (aref first-twelve i) ?0)
                          (if (= (% i 2) 0) 1 3)))))
    (number-to-string (% (- 10 (% sum 10)) 10))))

(defun ks/google-books--isbn10-check-digit (first-nine)
  "Return the ISBN-10 check digit for FIRST-NINE digits."
  (let ((sum 0))
    (dotimes (i 9)
      (setq sum (+ sum (* (- (aref first-nine i) ?0) (- 10 i)))))
    (let ((check (% (- 11 (% sum 11)) 11)))
      (if (= check 10) "X" (number-to-string check)))))

(defun ks/google-books--isbn-equivalents (isbn)
  "Return normalized ISBN plus its equivalent 10- or 13-digit form."
  (let ((normalized (ks/google-books--normalize-isbn isbn)))
    (cond
     ((= (length normalized) 10)
      (let ((first-twelve (concat "978" (substring normalized 0 9))))
        (list normalized
              (concat first-twelve
                      (ks/google-books--isbn13-check-digit first-twelve)))))
     ((and (= (length normalized) 13)
           (string-prefix-p "978" normalized))
      (let ((first-nine (substring normalized 3 12)))
        (list normalized
              (concat first-nine
                      (ks/google-books--isbn10-check-digit first-nine)))))
     ((= (length normalized) 13) (list normalized))
     (t nil))))

(defconst ks/google-books-publisher-overrides
  '(("9784627038394" . "森北出版")
    ("4627038399" . "森北出版"))
  "Publisher corrections keyed by normalized ISBN.")

(defun ks/google-books--duplicate-key (file isbns google-id)
  "Return an existing citekey if FILE already contains one of ISBNS or GOOGLE-ID."
  (let* ((entries (with-temp-buffer
                    (insert-file-contents file)
                    (car (parsebib-parse-bib-buffer :expand-strings t))))
         (normalized-isbns (delete-dups
                            (apply #'append
                                   (mapcar #'ks/google-books--isbn-equivalents isbns))))
         duplicate)
    (maphash
     (lambda (key entry)
       (let* ((isbn-field (cdr (assoc-string "isbn" entry t)))
              (existing-isbns (and isbn-field
                                   (split-string isbn-field "[,;[:space:]]+" t)))
              (url (cdr (assoc-string "url" entry t))))
         (when (or (seq-some
                    (lambda (existing-isbn)
                      (seq-some (lambda (equivalent)
                                  (member equivalent normalized-isbns))
                                (ks/google-books--isbn-equivalents existing-isbn)))
                    existing-isbns)
                   (and google-id url
                        (string-match-p
                         (format "[?&]id=%s\\(?:&\\|\\'\\)"
                                 (regexp-quote google-id))
                         url)))
           (setq duplicate key))))
     entries)
    duplicate))

(defun ks/google-books--existing-keys (file)
  "Return all citekeys parsed from BibTeX FILE."
  (let ((entries (with-temp-buffer
                   (insert-file-contents file)
                   (car (parsebib-parse-bib-buffer :expand-strings t))))
        keys)
    (unless (hash-table-p entries)
      (user-error "Could not parse BibTeX file: %s" file))
    (maphash (lambda (key _entry) (push key keys)) entries)
    keys))

(defun ks/google-books--key-exists-p (file key)
  "Return non-nil if BibTeX KEY already occurs in FILE, ignoring case."
  (seq-some (lambda (existing-key)
              (equal (downcase existing-key) (downcase key)))
            (ks/google-books--existing-keys file)))

(defun ks/google-books-add-to-bibliography (query)
  "Find a book by QUERY and append the selected Google Books result.
QUERY may be a title or a 10- or 13-digit ISBN.  The suggested citekey
uses author-year-short-title form, with a numbered suffix on collisions."
  (interactive "sBook title or ISBN: ")
  (let* ((digits (replace-regexp-in-string "[^0-9Xx]" "" query))
         (isbn-query-p (memq (length digits) '(10 13)))
         (api-query (if isbn-query-p
                        (concat "isbn:" digits)
                      (concat "intitle:" query)))
         (first-items (ks/google-books--search api-query))
         ;; `intitle:' can be too strict for some catalog records;
         ;; retry a title search without a field restriction.
         (items (or first-items
                    (and (not isbn-query-p)
                         (progn
                           (message "No intitle matches; retrying broader search...")
                           (ks/google-books--search query)))))
         (_ (unless items
              (user-error "No Google Books results for: %s" query)))
         (choices (mapcar (lambda (item)
                            (cons (ks/google-books--display item) item))
                          items))
         (choice (completing-read "Google Books result: "
                                  (mapcar #'car choices) nil t))
         (item (cdr (assoc choice choices)))
         (info (alist-get 'volumeInfo item))
         (title (string-join
                 (delq nil (list (alist-get 'title info)
                                 (alist-get 'subtitle info)))
                 ": "))
         (authors (alist-get 'authors info))
         (author-value (and authors (string-join authors " and ")))
         (published (alist-get 'publishedDate info))
         (year (and (stringp published)
                    (string-match "\\`[0-9][0-9][0-9][0-9]" published)
                    (match-string 0 published)))
         (key-entry (delq nil
                          (list (when author-value
                                  (cons "author" author-value))
                                (cons "title" title)
                                (when year (cons "year" year)))))
         (isbns (delq nil
                      (list (ks/google-books--isbn info "ISBN_13")
                            (ks/google-books--isbn info "ISBN_10"))))
         (isbn (car isbns))
         (url (alist-get 'infoLink info))
         (google-id (alist-get 'id item))
         (bibfile (expand-file-name ks/google-books-bibliography))
         (duplicate-key (ks/google-books--duplicate-key
                         bibfile isbns google-id))
         (_ (when duplicate-key
              (user-error "Duplicate book already exists as BibTeX key: %s"
                          duplicate-key)))
         (existing-keys (ks/google-books--existing-keys bibfile))
         (publisher
          (or (let ((api-publisher (alist-get 'publisher info)))
                (and (stringp api-publisher)
                     (not (string-empty-p (string-trim api-publisher)))
                     (string-trim api-publisher)))
              (let* ((fallback
                      (seq-some
                       (lambda (candidate)
                         (cdr (assoc (ks/google-books--normalize-isbn candidate)
                                     ks/google-books-publisher-overrides)))
                       isbns))
                     (manual
                      (read-string
                       (if fallback
                           (format "Publisher (RET uses %s): " fallback)
                         "Publisher required (empty cancels): ")
                       nil nil fallback)))
                (or (and (not (string-empty-p manual)) manual)
                    fallback
                    (user-error "Publisher is required; import cancelled")))))
         (default-key (ks/bibtex--unique-key
                       (ks/bibtex--suggest-key key-entry)
                       nil existing-keys))
         (key (read-string "BibTeX key: " default-key))
         (fields (delq nil
                       (list (when author-value
                               (cons "author" author-value))
                             (cons "title" title)
                             (when publisher (cons "publisher" publisher))
                             (when year (cons "year" year))
                             (when isbn (cons "isbn" isbn))
                             (when url (cons "url" url)))))
         (entry (format "@book{%s,\n%s\n}"
                        key
                        (mapconcat (lambda (field)
                                     (format "  %s = {%s}"
                                             (car field) (cdr field)))
                                   fields ",\n"))))
    (unless (and (stringp title) (not (string-empty-p title)))
      (user-error "Selected record has no title"))
    (when (ks/google-books--key-exists-p bibfile key)
      (user-error "BibTeX key already exists: %s" key))
    (unless (yes-or-no-p
             (format "Append %s (%s) to %s? "
                     title (or year "year unknown") bibfile))
      (user-error "Cancelled"))
    (with-current-buffer (find-file-noselect bibfile)
      (goto-char (point-max))
      (insert "\n\n" entry "\n")
      (save-buffer))
    (message "Added %s to %s" key bibfile)
    (when (yes-or-no-p (format "Create or open its Citar Org-roam note now? "))
      (unless (fboundp 'citar-open-notes)
        (user-error "Citar is unavailable; the BibTeX entry was added but no note was created"))
      (citar-open-notes (list key)))))

(global-set-key (kbd "C-c B") #'ks/google-books-add-to-bibliography)

(defcustom ks/bibtex-rekey-search-roots
  '("~/myspace/org-roam" "~/myspace/snowfox.site/articles")
  "Directories searched for citation references when rekeying a BibTeX entry."
  :type '(repeat directory))

(defun ks/bibtex--plain-field (text)
  "Return a simple readable form of BibTeX TEXT for key suggestions."
  (let ((text (or text "")))
    (setq text (replace-regexp-in-string "\\\\[[:alpha:]]+\\*?" "" text))
    (setq text (replace-regexp-in-string "[{}]" "" text))
    (string-trim (replace-regexp-in-string "[ \t\n]+" " " text))))

(defun ks/bibtex--slug (text)
  "Normalize TEXT into a lowercase, hyphen-separated key component."
  (let ((slug (downcase
               (replace-regexp-in-string
                "[^[:alnum:]]+" "-" (ks/bibtex--plain-field text)))))
    (replace-regexp-in-string "\\`-+\\|-+\\'" "" slug)))

(defun ks/bibtex--field (entry field)
  "Get FIELD from parsed BibTeX ENTRY, case-insensitively."
  (cdr (assoc-string field entry t)))

(defun ks/bibtex--first-author-slug (authors)
  "Return the surname slug of the first BibTeX AUTHORS entry."
  (let* ((first (car (split-string (ks/bibtex--plain-field authors)
                                   "[ \t\n]+and[ \t\n]+" t)))
         (surname (when first
                    (if (string-match-p "," first)
                        (car (split-string first "," t))
                      (car (last (split-string first "[ \t\n]+" t))))))
         (slug (ks/bibtex--slug surname)))
    (unless (string-empty-p slug) slug)))

(defun ks/bibtex--suggest-key (entry)
  "Suggest an author-year-title citekey for parsed BibTeX ENTRY.
The suggestion is editable; Japanese names and titles are retained as Unicode."
  (let* ((author (or (ks/bibtex--first-author-slug
                      (or (ks/bibtex--field entry "author")
                          (ks/bibtex--field entry "editor")))
                    "anon"))
         (date (or (ks/bibtex--field entry "year")
                   (ks/bibtex--field entry "date") ""))
         (year (if (string-match "[0-9]\\{4\\}" date)
                   (match-string 0 date)
                 "nd"))
         (title-slug (ks/bibtex--slug (ks/bibtex--field entry "title")))
         (all-title-words (split-string title-slug "-+" t))
         (meaningful-title-words
          (seq-remove (lambda (word)
                        (member word '("a" "an" "the" "of" "to" "for"
                                       "and" "in" "on" "by" "with" "from")))
                      all-title-words))
         (title-words (seq-take (or meaningful-title-words all-title-words) 3))
         (title (string-join title-words "-")))
    (when (> (length title) 36)
      (setq title (substring title 0 36)))
    (format "%s%s-%s" author year (if (string-empty-p title) "untitled" title))))

(defun ks/bibtex--current-keys ()
  "Return all citekeys in the current BibTeX buffer."
  (let* ((entries (save-excursion
                    (save-restriction
                      (widen)
                      (goto-char (point-min))
                      (car (parsebib-parse-bib-buffer :expand-strings t)))))
         keys)
    (unless (hash-table-p entries)
      (user-error "Could not parse the current BibTeX buffer"))
    (maphash (lambda (key _entry) (push key keys)) entries)
    keys))

(defun ks/bibtex--key-used-p (key keys)
  "Return non-nil if KEY occurs in KEYS, ignoring case."
  (seq-some (lambda (candidate)
              (equal (downcase candidate) (downcase key)))
            keys))

(defun ks/bibtex--unique-key (base old-key keys)
  "Return BASE or a numbered variant not used by KEYS (except OLD-KEY).
When OLD-KEY is nil, no existing key is excluded."
  (let ((occupied (seq-remove
                   (lambda (key)
                     (and old-key
                          (equal (downcase key) (downcase old-key))))
                   keys))
        (candidate base)
        (suffix 2))
    (while (ks/bibtex--key-used-p candidate occupied)
      (setq candidate (format "%s-%d" base suffix)
            suffix (1+ suffix)))
    candidate))

(defun ks/bibtex--citekey-regexp (key)
  "Return a regexp matching KEY as a complete citekey token."
  (concat "\\(^\\|[^[:alnum:]_./+-]\\)\\("
          (regexp-quote key)
          "\\)\\($\\|[^[:alnum:]_./+-]\\)"))

(defun ks/bibtex--search-files-containing-key (key)
  "Return text files under `ks/bibtex-rekey-search-roots' containing KEY."
  (unless (executable-find "rg")
    (user-error "ripgrep (rg) is required for safe citation-reference search"))
  (let ((roots (seq-filter #'file-directory-p
                           (mapcar #'expand-file-name
                                   ks/bibtex-rekey-search-roots))))
    (unless roots
      (user-error "None of `ks/bibtex-rekey-search-roots' exist"))
    (let* ((extensions '("org" "tex" "md" "markdown" "rst" "txt"))
           (globs (apply #'append
                         (mapcar (lambda (extension)
                                   (list "--glob" (concat "*." extension)))
                                 extensions)))
           (args (append '("--files-with-matches" "--fixed-strings"
                           "--hidden" "--no-ignore")
                         globs
                         '("--glob" "!**/.git/**" "--")
                         (cons key roots))))
      (with-temp-buffer
        (let ((status (apply #'process-file "rg" nil t nil args)))
          (cond
           ((equal status 1) nil)
           ((equal status 0) (delete-dups (split-string (buffer-string) "\n" t)))
           (t (user-error "ripgrep failed (status %s): %s"
                          status (string-trim (buffer-string))))))))))

(defun ks/bibtex--live-buffer-for-file (file)
  "Return a visiting buffer for FILE, if one exists."
  (seq-some
   (lambda (buffer)
     (with-current-buffer buffer
       (and buffer-file-name
            (condition-case nil
                (file-equal-p buffer-file-name file)
              (error nil)))))
   (buffer-list)))

(defun ks/bibtex--matches-in-current-buffer (file regexp)
  "Collect (FILE LINE TEXT) matches for REGEXP in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (let (matches)
      (while (re-search-forward regexp nil t)
        (let ((key-end (match-end 2))
              (line (line-number-at-pos))
              (text (string-trim
                     (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))))
          (push (list file line text) matches)
          (goto-char key-end)))
      (nreverse matches))))

(defun ks/bibtex--citation-matches (key)
  "Find exact textual references to KEY in the configured source directories."
  (let ((regexp (ks/bibtex--citekey-regexp key))
        matches)
    (dolist (file (ks/bibtex--search-files-containing-key key))
      (let ((buffer (ks/bibtex--live-buffer-for-file file)))
        (setq matches
              (append matches
                      (if buffer
                          (with-current-buffer buffer
                            (ks/bibtex--matches-in-current-buffer file regexp))
                        (with-temp-buffer
                          (insert-file-contents file)
                          (ks/bibtex--matches-in-current-buffer file regexp)))))))
    matches))

(defun ks/bibtex--assert-writable-files (files)
  "Signal an error if any FILE cannot safely be edited."
  (dolist (file files)
    (let ((buffer (ks/bibtex--live-buffer-for-file file)))
      (unless (and (file-writable-p file)
                   (or (null buffer)
                       (not (buffer-local-value 'buffer-read-only buffer))))
        (user-error "Reference file is read-only: %s" file)))))

(defun ks/bibtex--show-rekey-preview (old-key new-key matches)
  "Display a preview of changing OLD-KEY to NEW-KEY and its references."
  (with-output-to-temp-buffer "*BibTeX citekey rekey preview*"
    (princ (format "BibTeX citekey: %s -> %s\n\n" old-key new-key))
    (if matches
        (progn
          (princ (format "Exact citekey occurrences to replace: %d\n\n"
                         (length matches)))
          (dolist (match matches)
            (princ (format "%s:%d: %s\n"
                           (nth 0 match) (nth 1 match) (nth 2 match)))))
      (princ "No matching text references were found in the configured roots.\n"))))

(defun ks/bibtex--replace-key-in-file (file regexp new-key)
  "Replace REGEXP with NEW-KEY in FILE's visiting buffer; return count."
  (let ((buffer (or (ks/bibtex--live-buffer-for-file file)
                    (find-file-noselect file)))
        (count 0))
    (with-current-buffer buffer
      (atomic-change-group
        (save-excursion
          (goto-char (point-min))
          (while (re-search-forward regexp nil t)
            (replace-match new-key t t nil 2)
            (setq count (1+ count))
            (goto-char (point-min)))))
      count)))

(defun ks/bibtex-rekey-entry-at-point ()
  "Rename the BibTeX entry at point and update exact textual references.
The proposed key follows author-year-short-title form.  Review the preview;
changes are left unsaved so they can be checked and saved together."
  (interactive)
  (require 'bibtex)
  (unless (and buffer-file-name
               (string-equal (downcase (or (file-name-extension buffer-file-name) ""))
                             "bib"))
    (user-error "Run this command in the .bib file containing the entry"))
  (unless (derived-mode-p 'bibtex-mode)
    (user-error "Switch this buffer to `bibtex-mode' first"))
  (when (or buffer-read-only (not (file-writable-p buffer-file-name)))
    (user-error "The current BibTeX file is read-only"))
  (let* ((origin (point))
         (entry-beg (save-excursion (bibtex-beginning-of-entry)))
         (entry-end (save-excursion
                      (goto-char entry-beg)
                      (bibtex-end-of-entry))))
    (unless (and (<= entry-beg origin) (<= origin entry-end))
      (user-error "Point is not inside a BibTeX entry"))
    (let* ((entry (save-excursion
                    (goto-char entry-beg)
                    (bibtex-parse-entry t)))
           (type (downcase (or (ks/bibtex--field entry "=type=") "")))
           (old-key (ks/bibtex--field entry "=key="))
           (key-start (save-excursion
                        (goto-char entry-beg)
                        (unless (re-search-forward
                                 "^[ \t]*@[[:alpha:]][[:alnum:]_-]*[ \t]*[{(][ \t]*"
                                 entry-end t)
                          (user-error "Could not locate the citekey in this entry"))
                        (point)))
           (keys (ks/bibtex--current-keys)))
      (when (member type '("comment" "preamble" "string"))
        (user-error "@%s entries do not have citekeys to rename" type))
      (unless (and (stringp old-key) (not (string-empty-p old-key)))
        (user-error "Could not read the current citekey"))
      (unless (and (<= (+ key-start (length old-key)) entry-end)
                   (save-excursion
                     (goto-char key-start)
                     (looking-at (regexp-quote old-key))))
        (user-error "Parsed citekey does not match the entry header"))
      (let* ((default-key (ks/bibtex--unique-key
                           (ks/bibtex--suggest-key entry) old-key keys))
             (new-key (downcase
                       (read-string (format "New citekey (suggestion: %s): " default-key)
                                    nil nil default-key))))
        (unless (string-match-p "\\`[[:alnum:]_./+-]+\\'" new-key)
          (user-error "Use only letters, numbers, dot, underscore, slash, plus, and hyphen"))
        (when (ks/bibtex--key-used-p new-key (delete old-key (copy-sequence keys)))
          (user-error "BibTeX key already exists: %s" new-key))
        (if (equal old-key new-key)
            (message "Citekey unchanged: %s" old-key)
          (let* ((matches (ks/bibtex--citation-matches old-key))
                 (files (delete-dups (mapcar #'car matches)))
                 (regexp (ks/bibtex--citekey-regexp old-key)))
            (ks/bibtex--assert-writable-files files)
            (ks/bibtex--show-rekey-preview old-key new-key matches)
            (unless (yes-or-no-p
                     (format "Rename key and update %d reference(s) in %d file(s)? "
                             (length matches) (length files)))
              (user-error "Cancelled; no buffers were changed"))
            (atomic-change-group
              (delete-region key-start (+ key-start (length old-key)))
              (goto-char key-start)
              (insert new-key))
            (let ((updated 0))
              (dolist (file files)
                (setq updated
                      (+ updated
                         (ks/bibtex--replace-key-in-file file regexp new-key))))
              (message
               "Renamed %s -> %s; updated %d reference(s) in %d file(s). Buffers are unsaved; review and use C-x s."
               old-key new-key updated (length files)))))))))



(defun ks-make-bibtex-symbolic-link (bibkey path)
  (let* ((default-directory my-ref-pdfs)
         (target (f-relative path)))
    (shell-command-to-string
     (s-lex-format "ln -s \"${target}\" ${bibkey}.pdf"))))

(defcustom ks/papers-directory "~/myspace/Papers"
  "Directory recursively scanned for PDFs without bibliography records."
  :type 'directory)

(defcustom ks/papers-import-search-pages 2
  "Number of opening PDF pages passed to `pdftotext' for metadata lookup."
  :type 'integer)

(defcustom ks/papers-use-structural-metadata t
  "Whether to extract title and author hints from PDF layout using pdftohtml."
  :type 'boolean)

(defcustom ks/papers-import-api-result-limit 10
  "Maximum number of candidates requested from each metadata API."
  :type 'integer)

(defcustom ks/papers-use-gptel-for-metadata t
  "Whether to offer gptel-assisted metadata extraction for Papers PDFs.
The user is asked before extracted PDF text is sent to the configured provider."
  :type 'boolean)

(defcustom ks/papers-gptel-timeout 90
  "Maximum number of seconds to wait for gptel metadata extraction."
  :type 'integer)

(defcustom ks/papers-gptel-max-input-chars 12000
  "Maximum number of extracted opening-page characters sent to gptel."
  :type 'integer)

(defvar ks/papers--search-diagnostics nil
  "Search attempts for the current Papers PDF import.")

(defvar ks/papers--structural-error nil
  "Last error raised while parsing a PDF's structural metadata.")

(defun ks/papers--json-get (key object)
  "Get KEY from JSON alist OBJECT, accepting a string or symbol KEY."
  (let ((symbol (if (symbolp key) key (intern key))))
    (cdr (assq symbol object))))

(defun ks/papers--first (value)
  "Return the first element of JSON array VALUE, or VALUE if scalar."
  (if (and (consp value) (not (stringp value))) (car value) value))

(defun ks/papers--http-json (url)
  "Request URL synchronously and return its JSON body, or nil on HTTP error."
  (let ((buffer (url-retrieve-synchronously url t t 30)))
    (when buffer
      (unwind-protect
          (with-current-buffer buffer
            (let* ((status (or (and (boundp 'url-http-response-status)
                                    url-http-response-status)
                               (save-excursion
                                 (goto-char (point-min))
                                 (when (re-search-forward
                                        "\\`HTTP/[0-9.]+[ \t]+\\([0-9][0-9][0-9]\\)"
                                        (line-end-position) t)
                                   (string-to-number (match-string 1)))))))
              (when (and status (<= 200 status) (< status 300))
                (goto-char (point-min))
                (when (re-search-forward "\r?\n\r?\n" nil t)
                  (condition-case nil
                      (json-parse-buffer :object-type 'alist
                                         :array-type 'list
                                         :null-object nil
                                         :false-object nil)
                    (error nil))))))
        (when (buffer-live-p buffer)
          (kill-buffer buffer))))))

(defun ks/papers--note-search-diagnostic (format-string &rest args)
  "Record and display a search diagnostic using FORMAT-STRING and ARGS."
  (let ((entry (apply #'format format-string args)))
    (push entry ks/papers--search-diagnostics)
    (message "%s" entry)
    entry))

(defun ks/papers--note-api-search (source query records)
  "Record the number of RECORDS returned by SOURCE for QUERY."
  (ks/papers--note-search-diagnostic
   "%s search returned %d record(s) for: %s"
   source (length records)
   (if (> (length query) 120) (concat (substring query 0 117) "...") query))
  records)

(defun ks/papers--safe-http-json (url source)
  "Request URL, reporting SOURCE failures without stopping other lookups."
  (condition-case err
      (or (ks/papers--http-json url)
          (progn
            (ks/papers--note-search-diagnostic
             "%s API returned no usable HTTP/JSON response" source)
            nil))
    (error
     (ks/papers--note-search-diagnostic
      "%s API request failed: %s" source (error-message-string err))
     nil)))

(defun ks/papers--year-from-date (date-object)
  "Extract a publication year from Crossref DATE-OBJECT."
  (let* ((parts (ks/papers--json-get "date-parts" date-object))
         (first-date (car parts))
         (year (car first-date)))
    (cond ((numberp year) (number-to-string year))
          ((stringp year) year))))

(defun ks/papers--crossref-year (item)
  "Extract the best available year from Crossref ITEM."
  (seq-some (lambda (field)
              (ks/papers--year-from-date
               (ks/papers--json-get field item)))
            '(published-print published-online issued created)))

(defun ks/papers--creator-list (creators)
  "Format Crossref or DataCite CREATORS as a BibTeX author string."
  (let ((names
         (delq nil
               (mapcar
                (lambda (creator)
                  (let* ((family (ks/papers--json-get "family" creator))
                         (given (ks/papers--json-get "given" creator))
                         (family-name (or (ks/papers--json-get "familyName" creator)
                                          family))
                         (given-name (or (ks/papers--json-get "givenName" creator)
                                         given))
                         (plain-name (ks/papers--json-get "name" creator)))
                    (cond ((and family-name given-name)
                           (format "%s, %s" family-name given-name))
                          (family-name family-name)
                          ((stringp plain-name) plain-name)
                          (t nil))))
                creators))))
    (when names (string-join names " and "))))

(defun ks/papers--crossref-entry-type (type)
  "Map Crossref TYPE to a conservative BibTeX entry type."
  (pcase type
    ("journal-article" "article")
    ("proceedings-article" "inproceedings")
    ("book-chapter" "incollection")
    ("book" "book")
    (_ "misc")))

(defun ks/papers--record-from-crossref (item)
  "Convert Crossref ITEM to an internal bibliography record."
  (let ((title (ks/papers--first (ks/papers--json-get "title" item)))
        (journal (ks/papers--first
                  (ks/papers--json-get "container-title" item)))
        (authors (ks/papers--creator-list
                  (ks/papers--json-get "author" item))))
    (list (cons 'source "Crossref")
          (cons 'entry-type
                (ks/papers--crossref-entry-type
                 (ks/papers--json-get "type" item)))
          (cons 'title title)
          (cons 'author authors)
          (cons 'journal journal)
          (cons 'booktitle (and (equal (ks/papers--json-get "type" item)
                                       "proceedings-article")
                                journal))
          (cons 'year (ks/papers--crossref-year item))
          (cons 'volume (ks/papers--json-get "volume" item))
          (cons 'number (ks/papers--json-get "issue" item))
          (cons 'pages (or (ks/papers--json-get "page" item)
                           (ks/papers--json-get "article-number" item)))
          (cons 'doi (ks/papers--json-get "DOI" item))
          (cons 'url (ks/papers--json-get "URL" item))
          (cons 'publisher (ks/papers--json-get "publisher" item))
          (cons 'score (ks/papers--json-get "score" item)))))

(defun ks/papers--datacite-entry-type (attributes)
  "Map DataCite ATTRIBUTES to a conservative BibTeX entry type."
  (let* ((types (ks/papers--json-get "types" attributes))
         (bibtex-type (ks/papers--json-get "bibtex" types))
         (resource-type (ks/papers--json-get "resourceTypeGeneral" types)))
    (cond ((member bibtex-type '("article" "article-journal")) "article")
          ((equal bibtex-type "inproceedings") "inproceedings")
          ((equal bibtex-type "book") "book")
          ((equal resource-type "ScholarlyArticle") "article")
          (t "misc"))))

(defun ks/papers--record-from-datacite (item)
  "Convert DataCite ITEM to an internal bibliography record."
  (let* ((attributes (ks/papers--json-get "attributes" item))
         (title-object (car (ks/papers--json-get "titles" attributes)))
         (year (ks/papers--json-get "publicationYear" attributes))
         (doi (ks/papers--json-get "doi" attributes)))
    (list (cons 'source "DataCite")
          (cons 'entry-type (ks/papers--datacite-entry-type attributes))
          (cons 'title (ks/papers--json-get "title" title-object))
          (cons 'author (ks/papers--creator-list
                         (ks/papers--json-get "creators" attributes)))
          (cons 'journal nil)
          (cons 'booktitle nil)
          (cons 'year (if (numberp year) (number-to-string year) year))
          (cons 'volume nil)
          (cons 'number nil)
          (cons 'pages nil)
          (cons 'doi doi)
          (cons 'url (ks/papers--json-get "url" attributes))
          (cons 'publisher (ks/papers--json-get "publisher" attributes))
          (cons 'score nil))))

(defun ks/papers--crossref-by-doi (doi)
  "Return Crossref metadata records for DOI."
  (let* ((url (format "https://api.crossref.org/works/%s" doi))
         (json (ks/papers--safe-http-json url "Crossref"))
         (item (ks/papers--json-get "message" json)))
    (when item (list (ks/papers--record-from-crossref item)))))

(defun ks/papers--datacite-by-doi (doi)
  "Return DataCite metadata records for DOI."
  (let* ((url (format "https://api.datacite.org/dois/%s" doi))
         (json (ks/papers--safe-http-json url "DataCite"))
         (item (ks/papers--json-get "data" json)))
    (when item (list (ks/papers--record-from-datacite item)))))

(defun ks/papers--crossref-search (query)
  "Search Crossref with bibliographic QUERY."
  (let* ((url (format "https://api.crossref.org/works?query.bibliographic=%s&rows=%d"
                      (url-hexify-string query)
                      ks/papers-import-api-result-limit))
         (json (ks/papers--safe-http-json url "Crossref"))
         (message-object (ks/papers--json-get "message" json))
         (records (mapcar #'ks/papers--record-from-crossref
                          (ks/papers--json-get "items" message-object))))
    (ks/papers--note-api-search "Crossref bibliographic" query records)))

(defun ks/papers--datacite-search (query)
  "Search DataCite with free-text QUERY."
  (let* ((url (format "https://api.datacite.org/dois?query=%s&page%%5Bsize%%5D=%d"
                      (url-hexify-string query)
                      ks/papers-import-api-result-limit))
         (json (ks/papers--safe-http-json url "DataCite"))
         (records (mapcar #'ks/papers--record-from-datacite
                          (ks/papers--json-get "data" json))))
    (ks/papers--note-api-search "DataCite full-text" query records)))

(defun ks/papers--datacite-title-search (title)
  "Search DataCite's title field for TITLE."
  (let* ((escaped-title (replace-regexp-in-string
                         "[\\\\\"]" "\\\\\\\\\\&" title))
         (query (format "titles.title:\"%s\"" escaped-title))
         (url (format "https://api.datacite.org/dois?query=%s&page%%5Bsize%%5D=%d"
                      (url-hexify-string query)
                      ks/papers-import-api-result-limit))
         (json (ks/papers--safe-http-json url "DataCite title"))
         (records (mapcar #'ks/papers--record-from-datacite
                          (ks/papers--json-get "data" json))))
    (ks/papers--note-api-search "DataCite title-field" query records)))

(defun ks/papers--unique-records (records)
  "Keep RECORDS unique by DOI, preserving provider order."
  (let (seen result)
    (dolist (record records)
      (let ((doi (ks/papers--json-get 'doi record)))
        (unless (and doi (member (downcase doi) seen))
          (when doi (push (downcase doi) seen))
          (push record result))))
    (nreverse result)))

(defun ks/papers--match-normalize (text)
  "Normalize TEXT for title and author matching."
  (let ((case-fold-search t))
    (string-trim
     (replace-regexp-in-string
      "[ \t]+" " "
      (replace-regexp-in-string "[^[:alnum:]]+" " "
                                (downcase (ks/bibtex--plain-field text)))))))

(defun ks/papers--match-tokens (text)
  "Return meaningful matching tokens from TEXT."
  (seq-remove
   (lambda (word) (member word '("a" "an" "and" "for" "in" "of" "on" "the" "to")))
   (delete-dups (split-string (ks/papers--match-normalize text) " " t))))

(defun ks/papers--record-match-score (record hints)
  "Return a transparent title/author/year match score for RECORD and HINTS."
  (let* ((wanted-title (ks/papers--json-get 'title hints))
         (actual-title (ks/papers--json-get 'title record))
         (wanted-tokens (ks/papers--match-tokens wanted-title))
         (actual-tokens (ks/papers--match-tokens actual-title))
         (overlap (seq-count (lambda (token) (member token actual-tokens))
                             wanted-tokens))
         (title-score (if (null wanted-tokens) 0
                        (if (equal (ks/papers--match-normalize wanted-title)
                                   (ks/papers--match-normalize actual-title))
                            100
                          (/ (* 100 overlap) (length wanted-tokens)))))
         (wanted-author (ks/bibtex--first-author-slug
                         (ks/papers--json-get 'author hints)))
         (actual-author (ks/bibtex--first-author-slug
                         (ks/papers--json-get 'author record)))
         (wanted-year (ks/papers--json-get 'year hints))
         (actual-year (ks/papers--json-get 'year record))
         (wanted-journal (ks/papers--json-get 'journal hints))
         (actual-venue (or (ks/papers--json-get 'journal record)
                           (ks/papers--json-get 'booktitle record))))
    (+ title-score
       (if (and wanted-author actual-author
                (equal wanted-author actual-author)) 30 0)
       (if (and wanted-year actual-year
                (equal (format "%s" wanted-year) (format "%s" actual-year))) 10 0)
       (if (and wanted-journal actual-venue
                (equal (ks/papers--match-normalize wanted-journal)
                       (ks/papers--match-normalize actual-venue))) 8 0))))

(defun ks/papers--rank-records (records hints)
  "Rank RECORDS against structured metadata HINTS by match score."
  (if (null hints)
      records
    (let ((ranked
           (mapcar (lambda (record)
                     (let ((score (ks/papers--record-match-score record hints)))
                       (cons (ks/papers--record-put record 'match-score score)
                             score)))
                   records)))
      (mapcar #'car
              (sort ranked (lambda (left right) (> (cdr left) (cdr right))))))))

(defun ks/papers--search-records (query &optional doi hints)
  "Find metadata by DOI or structured hints, falling back to QUERY.
When HINTS contains a title, search it directly and use title/author/year
matching to rank the combined Crossref and DataCite candidates."
  (let ((records (when doi
                   (append (ks/papers--crossref-by-doi doi)
                           (ks/papers--datacite-by-doi doi)))))
    (unless records
      (let* ((title (ks/papers--json-get 'title hints))
             (author (ks/papers--json-get 'author hints))
             (queries (delete-dups
                       (delq nil
                             (list (and title author
                                        (format "%s %s" title author))
                                   title
                                   (unless title query))))))
        (when title
          (setq records (append records
                                (ks/papers--datacite-title-search title))))
        (dolist (search-query queries)
          (setq records
                (append records
                        (ks/papers--crossref-search search-query)
                        (ks/papers--datacite-search search-query))))))
    (ks/papers--rank-records (ks/papers--unique-records records) hints)))

(defun ks/papers--extract-pdf-text (file)
  "Extract opening pages of PDF FILE with pdftotext; never perform OCR."
  (unless (executable-find "pdftotext")
    (user-error "pdftotext is required; OCR is intentionally not run"))
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8-unix)
          (status (process-file "pdftotext" nil t nil
                                "-f" "1" "-l"
                                (number-to-string ks/papers-import-search-pages)
                                "-layout" file "-")))
      (unless (and (integerp status) (= status 0))
        (user-error "pdftotext failed for %s" file))
      (let ((text (string-trim (buffer-string))))
        (when (string-empty-p text)
          (user-error "No extractable text in %s; OCR is not performed" file))
        text))))

(defun ks/papers--first-page-text (text)
  "Return the first page from extracted PDF TEXT."
  (car (split-string text "\f" t)))

(defun ks/papers--extract-doi (text)
  "Extract a likely DOI from opening-page TEXT, if present."
  (let ((case-fold-search t)
        (first-page (or (ks/papers--first-page-text (or text "")) "")))
    (when (string-match
           "\\(10\\.[0-9]\\{4,9\\}/[-._;()/:[:alnum:]]+\\)"
           first-page)
      (replace-regexp-in-string "[.,;:!?]+\\'" ""
                                (match-string 1 first-page)))))

(defun ks/papers--search-query-from-text (text)
  "Return a short, whitespace-normalized query from opening-page TEXT."
  (let* ((first-page (replace-regexp-in-string
                      "[\n\r\t\f]+" " "
                      (ks/papers--first-page-text text)))
         (query (string-trim (replace-regexp-in-string "[ ]+" " " first-page))))
    (substring query 0 (min (length query) 800))))

(defun ks/papers--xml-node-text (node)
  "Return all text nested in XML NODE."
  (mapconcat (lambda (child)
               (if (stringp child) child
                 (ks/papers--xml-node-text child)))
             (xml-node-children node) ""))

(defun ks/papers--pdf-line-from-runs (runs)
  "Combine positioned PDF text RUNS into one line plist."
  (let ((ordered (sort (copy-sequence runs)
                       (lambda (left right)
                         (< (plist-get left :left) (plist-get right :left)))))
        (text "")
        (right nil)
        (top nil)
        (leftmost nil)
        (rightmost nil)
        (height 0)
        (font-size 0)
        (families nil))
    (dolist (run ordered)
      (let ((run-left (plist-get run :left))
            (run-right (+ (plist-get run :left) (plist-get run :width)))
            (run-text (plist-get run :text)))
        (when (and right (> (- run-left right) 2))
          (setq text (concat text " ")))
        (setq text (concat text run-text)
              right run-right
              top (if top (min top (plist-get run :top))
                    (plist-get run :top))
              leftmost (if leftmost (min leftmost run-left) run-left)
              rightmost (if rightmost (max rightmost run-right) run-right)
              height (max height (plist-get run :height))
              font-size (max font-size (plist-get run :font-size))
              families (append families (plist-get run :families)))))
    (list :top top :left leftmost :width (- rightmost leftmost)
          :height height :font-size font-size
          :families (delete-dups families)
          :bold (seq-some (lambda (family)
                            (and (stringp family)
                                 (string-match-p
                                  "\\(?:CMBX\\|Bold\\|bold\\|Heavy\\|Semibold\\)"
                                  family)))
                          families)
          :text (string-trim (replace-regexp-in-string
                              "[[:space:]]+" " " text)))))

(defun ks/papers--pdf-layout-lines (page fonts)
  "Convert PDTOHTML PAGE text nodes to ordered lines using FONTS."
  (let* ((runs
          (delq nil
                (mapcar
                 (lambda (node)
                   (let* ((font-id (xml-get-attribute node 'font))
                          (font (gethash font-id fonts))
                          (text (string-trim
                                 (ks/papers--xml-node-text node))))
                     (when (not (string-empty-p text))
                       (list :top (string-to-number
                                   (or (xml-get-attribute node 'top) "0"))
                             :left (string-to-number
                                    (or (xml-get-attribute node 'left) "0"))
                             :width (string-to-number
                                     (or (xml-get-attribute node 'width) "0"))
                             :height (string-to-number
                                      (or (xml-get-attribute node 'height) "0"))
                             :font-size (or (plist-get font :size) 0)
                             :families (and (plist-get font :family)
                                            (list (plist-get font :family)))
                             :text text))))
                 (xml-get-children page 'text))))
         (ordered (sort runs
                        (lambda (left right)
                          (if (= (plist-get left :top) (plist-get right :top))
                              (< (plist-get left :left) (plist-get right :left))
                            (< (plist-get left :top) (plist-get right :top))))))
         (groups nil)
         (current nil)
         (group-top nil))
    (dolist (run ordered)
      (let ((top (plist-get run :top)))
        (if (and current (<= (abs (- top group-top)) 4))
            (push run current)
          (when current (push (nreverse current) groups))
          (setq current (list run)
                group-top top))))
    (when current (push (nreverse current) groups))
    (mapcar #'ks/papers--pdf-line-from-runs (nreverse groups))))

(defun ks/papers--pdf-noise-line-p (text)
  "Return non-nil when TEXT resembles front-matter noise, not a title/name."
  (let ((case-fold-search t))
    (string-match-p
     "\\(?:\\bdepartment\\b\\|\\buniversity\\b\\|\\bcollege\\b\\|\\binstitute\\b\\|\\bfaculty\\b\\|\\bschool\\b\\|\\babstract\\b\\|\\bkeywords?\\b\\|\\breceived\\b\\|\\baccepted\\b\\|\\bpublished\\b\\|\\bdoi\\b\\|@\\|https?://\\)"
     text)))

(defun ks/papers--pdf-title-score (line page-width page-height)
  "Score candidate title LINE against page dimensions."
  (let* ((text (plist-get line :text))
         (top (plist-get line :top))
         (center (/ (+ (plist-get line :left)
                       (/ (plist-get line :width) 2.0))
                    page-width))
         (center-distance (abs (- center 0.5)))
         (font-size (plist-get line :font-size))
         (width-ratio (/ (plist-get line :width) page-width))
         (uppercase (and (string-match-p "[[:alpha:]]" text)
                         (equal text (upcase text)))))
    (when (and (>= (length text) 12)
               (< top (* page-height 0.45))
               (not (ks/papers--pdf-noise-line-p text)))
      (+ (* 2.0 font-size)
         (* 80 width-ratio)
         (if (< center-distance 0.24) 14 0)
         (if (plist-get line :bold) 8 0)
         (if uppercase 7 0)
         (- (* 18 (/ top page-height)))))))

(defun ks/papers--pdf-title-lines (lines title-line page-width)
  "Return TITLE-LINE and any immediately wrapped lines from LINES."
  (let* ((ordered (sort (copy-sequence lines)
                        (lambda (left right)
                          (< (plist-get left :top) (plist-get right :top)))))
         (title-top (plist-get title-line :top))
         (last-top title-top)
         (title-size (plist-get title-line :font-size))
         (title-center (/ (+ (plist-get title-line :left)
                             (/ (plist-get title-line :width) 2.0))
                          page-width))
         (selected (list title-line)))
    (dolist (line ordered)
      (let* ((top (plist-get line :top))
             (center (/ (+ (plist-get line :left)
                           (/ (plist-get line :width) 2.0))
                        page-width)))
        (when (and (> top last-top)
                   (<= (- top last-top) (* 1.8 (max 1 title-size)))
                   (<= (abs (- (plist-get line :font-size) title-size)) 2)
                   (< (abs (- center title-center)) 0.12)
                   (not (ks/papers--pdf-noise-line-p
                         (plist-get line :text))))
          (push line selected)
          (setq last-top top))))
    (nreverse selected)))

(defun ks/papers--pdf-clean-author-line (text)
  "Remove common affiliation superscripts from author-line TEXT."
  (string-trim
   (replace-regexp-in-string
    "[[:space:]]*[*†‡]+\\'" ""
    (replace-regexp-in-string
     "[[:space:]]*[0-9]+\\(?:[,;][[:space:]]*[0-9]+\\)*\\'" ""
     text))))

(defun ks/papers--pdf-header-hints (lines title-top)
  "Extract year and journal-like text from header LINES above TITLE-TOP."
  (catch 'hints
    (dolist (line lines)
      (when (< (plist-get line :top) title-top)
        (let* ((text (plist-get line :text))
               (year-position (string-match
                               "\\b\\(?:19\\|20\\)[0-9][0-9]\\b" text)))
          (when year-position
            (let* ((year (match-string 0 text))
                   (prefix (substring text 0 year-position))
                   (prefix (replace-regexp-in-string
                            "[[:space:]#(),;:.]+\\'" "" prefix))
                   (prefix (replace-regexp-in-string
                            "[[:space:]]+[0-9]+[[:alnum:].-]*\\'" "" prefix))
                   (prefix (replace-regexp-in-string
                            "#[[:alpha:]][[:alnum:]]*[[:space:]]*" "" prefix))
                   (journal (string-trim
                             prefix "^[[:space:]#.,;:()]+"
                             "[[:space:]#.,;:()]+$")))
              (throw 'hints
                     (delq nil
                           (list (cons 'year year)
                                 (unless (string-empty-p journal)
                                   (cons 'journal journal))))))))))))

(defun ks/papers--extract-structural-metadata (file)
  "Extract local bibliographic search hints from FILE's first-page layout.
Use Poppler's pdftohtml XML positions and font metadata; never perform OCR."
  (when ks/papers-use-structural-metadata
    (if (not (executable-find "pdftohtml"))
        (progn
          (ks/papers--note-search-diagnostic
           "pdftohtml is unavailable; using text/gptel fallback")
          nil)
      (condition-case ks/papers--structural-error
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8-unix)
                  (status (process-file
                           "pdftohtml" nil t nil
                           "-xml" "-f" "1" "-l" "1" "-stdout" "-i"
                           file "-")))
              (unless (and (integerp status) (= status 0))
                (error "pdftohtml exited with status %s" status)))
            (goto-char (point-min))
            (when (re-search-forward "<!DOCTYPE[^>]*>" nil t)
              (replace-match ""))
            (let* ((root (car (xml-parse-region (point-min) (point-max))))
                   (page (car (xml-get-children root 'page))))
              (unless page (error "pdftohtml output contains no page"))
              (let* ((page-width (string-to-number
                                 (or (xml-get-attribute page 'width) "0")))
                     (page-height (string-to-number
                                   (or (xml-get-attribute page 'height) "0")))
                     (fonts (make-hash-table :test 'equal))
                     (_ (dolist (font (xml-get-children page 'fontspec))
                          (puthash
                           (xml-get-attribute font 'id)
                           (list :size (string-to-number
                                        (or (xml-get-attribute font 'size) "0"))
                                 :family (xml-get-attribute font 'family))
                           fonts)))
                     (lines (ks/papers--pdf-layout-lines page fonts))
                     (title-line nil)
                     (title-score nil))
                (when (and (> page-width 0) (> page-height 0))
                  (dolist (line lines)
                    (let ((score (ks/papers--pdf-title-score
                                  line page-width page-height)))
                      (when (and score (or (null title-score)
                                           (> score title-score)))
                        (setq title-line line
                              title-score score))))
                  (when title-line
                    (let* ((title-lines (ks/papers--pdf-title-lines
                                         lines title-line page-width))
                           (title (string-join
                                   (mapcar (lambda (line)
                                             (plist-get line :text))
                                           title-lines)
                                   " "))
                           (title-bottom (plist-get (car (last title-lines)) :top))
                           (content-top (* page-height 0.5))
                           (authors nil)
                           (centered-author-fallback nil))
                      (dolist (line lines)
                        (let ((text (plist-get line :text)))
                          (when (or (string-match-p
                                     "\\`\\(?:abstract\\|summary\\|keywords?\\)\\(?:[[:space:]:].*\\)?\\'"
                                     (downcase text))
                                    (string-match-p
                                     "\\`[0-9]+[.)]?[[:space:]]+[[:alpha:]]"
                                     text))
                            (when (> (plist-get line :top) title-bottom)
                              (setq content-top
                                    (min content-top (plist-get line :top)))))))
                      (dolist (line lines)
                        (let* ((text (ks/papers--pdf-clean-author-line
                                      (plist-get line :text)))
                               (center (/ (+ (plist-get line :left)
                                             (/ (plist-get line :width) 2.0))
                                          page-width)))
                          (when (and (> (plist-get line :top) title-bottom)
                                     (< (plist-get line :top) content-top)
                                     (<= (length text) 120)
                                     (string-match-p "[[:alpha:]]" text)
                                     (not (ks/papers--pdf-noise-line-p text))
                                     (or (plist-get line :bold)
                                         (< (abs (- center 0.5)) 0.30)))
                            (if (plist-get line :bold)
                                (push text authors)
                              (push text centered-author-fallback)))))
                      (let* ((author-lines (or authors centered-author-fallback))
                             (header (ks/papers--pdf-header-hints
                                      lines (plist-get title-line :top)))
                             (hints (append
                                     (list (cons 'title title))
                                     (when author-lines
                                       (list (cons 'author
                                                   (string-join
                                                    (nreverse
                                                     (delete-dups author-lines))
                                                    " and "))))
                                     header)))
                        hints))))))
        (error
         (ks/papers--note-search-diagnostic
          "Local PDF layout extraction failed for %s: %S"
          (file-name-nondirectory file)
          ks/papers--structural-error)
         nil))))))

(defun ks/papers--gptel-parse-hints (response)
  "Parse structured bibliographic hints from gptel RESPONSE.
The result is search guidance only; it is never imported as authoritative
metadata without a matching API record and the user's confirmation."
  (let* ((body (string-trim response))
         (case-fold-search t)
         parsed)
    (when (string-match
           "\\`[ \t\r\n]*```[[:alnum:]-]*[ \t\r\n]*\\(\\(?:.\\|\n\\)*\\)```[ \t\r\n]*\\'"
           body)
      (setq body (match-string 1 body)))
    (setq parsed
          (json-parse-string body :object-type 'alist :array-type 'list
                             :null-object nil :false-object nil))
    (let* ((title (ks/papers--json-get "title" parsed))
           (authors (ks/papers--json-get "authors" parsed))
           (author (cond ((stringp authors) authors)
                         ((listp authors)
                          (string-join (seq-filter #'stringp authors) " and "))))
           (year (ks/papers--json-get "year" parsed))
           (doi (ks/papers--extract-doi
                 (or (ks/papers--json-get "doi" parsed) "")))
           (hints (delq nil
                        (list (when (and (stringp title)
                                         (not (string-empty-p (string-trim title))))
                                (cons 'title (string-trim title)))
                              (when (and author (not (string-empty-p (string-trim author))))
                                (cons 'author (string-trim author)))
                              (when year
                                (cons 'year (format "%s" year)))
                              (when doi (cons 'doi doi))
                              (let ((journal (ks/papers--json-get "journal" parsed)))
                                (when (and (stringp journal)
                                           (not (string-empty-p (string-trim journal))))
                                  (cons 'journal (string-trim journal))))))))
      (when (or (assq 'title hints) (assq 'doi hints)) hints))))

(defun ks/papers--gptel-hints (text file)
  "Ask before sending opening-page TEXT for FILE to the configured gptel provider.
Return parsed metadata hints, or nil when declined/unavailable/unsuccessful."
  (when (and ks/papers-use-gptel-for-metadata
             (yes-or-no-p
              (format "Send up to %d extracted characters from %s to gptel for metadata extraction? "
                      ks/papers-gptel-max-input-chars
                      (file-name-nondirectory file))))
    (if (not (and (require 'gptel nil t)
                  (fboundp 'gptel-request)
                  (boundp 'gptel-backend) gptel-backend
                  (boundp 'gptel-model) gptel-model))
        (progn (message "gptel is not configured; continuing with text/API search") nil)
      (let* ((excerpt (substring text 0 (min (length text)
                                             ks/papers-gptel-max-input-chars)))
             (prompt (format
                      (concat "Extract bibliographic search hints from the text below. "
                              "Use only information explicitly printed in the text; do not guess. "
                              "Return one JSON object only, with keys title, authors, year, "
                              "journal, volume, issue_or_article_number, pages, doi. "
                              "Use a string for title/journal/year/volume/issue_or_article_number/pages/doi, "
                              "an array of author-name strings for authors, and null when absent. "
                              "Preserve the paper's original title and author spellings.\n\n"
                              "PDF opening-page text:\n%s")
                      excerpt))
             (system (concat "You extract bibliographic metadata for search, not for citation generation. "
                             "Never infer missing facts. Output valid JSON only."))
             (finished nil)
             (response nil)
             (request-status nil)
             (started-at (float-time)))
        (condition-case err
            (progn
              (gptel-request
               prompt :stream nil :system system
               :callback (lambda (answer info)
                           (setq response answer
                                 request-status (plist-get info :status)
                                 finished t)))
              (while (and (not finished)
                          (< (- (float-time) started-at) ks/papers-gptel-timeout))
                (accept-process-output nil 0.1))
              (cond
               ((not finished)
                (message "gptel metadata extraction timed out; continuing without hints")
                nil)
               ((not (stringp response))
                (message "gptel metadata extraction failed%s; continuing without hints"
                         (if request-status (concat ": " request-status) ""))
                nil)
               (t
                (condition-case parse-error
                    (or (ks/papers--gptel-parse-hints response)
                        (progn
                          (message "gptel returned no usable title/DOI; continuing with text search")
                          nil))
                  (error
                   (message "Could not parse gptel metadata JSON: %s"
                            (error-message-string parse-error))
                   nil)))))
          (error
           (message "gptel request failed: %s; continuing with text search"
                    (error-message-string err))
           nil))))))

(defun ks/papers--normalize-doi (doi)
  "Normalize DOI strings for matching."
  (when (stringp doi)
    (downcase
     (string-trim
      (replace-regexp-in-string
       "\\`\\(?:https?://\\(?:dx\\.\\)?doi\\.org/\\|doi:[ \t]*\\)" "" doi)))))

(defun ks/papers--field-files (entry)
  "Return attachment paths parsed from BibTeX ENTRY's file field."
  (let ((field (ks/bibtex--field entry "file")))
    (when (and field (not (string-empty-p field)))
      (let ((default-files
             (and (fboundp 'citar-file--parser-default)
                  (ignore-errors (citar-file--parser-default field))))
            (triplet-files
             (and (fboundp 'citar-file--parser-triplet)
                  (ignore-errors (citar-file--parser-triplet field)))))
        (or (delete-dups (append default-files triplet-files))
            (split-string (ks/bibtex--plain-field field) ";" t))))))

(defun ks/papers--same-file-p (candidate pdf bibfile)
  "Return non-nil when attachment CANDIDATE resolves to PDF."
  (let ((path (expand-file-name candidate (file-name-directory bibfile))))
    (condition-case nil
        (file-equal-p path pdf)
      (error (equal (expand-file-name path) (expand-file-name pdf))))))

(defun ks/papers--entry-for-file (pdf bibfile entries)
  "Return (KEY . ENTRY) when PDF is already named in a BibTeX file field."
  (let (found)
    (maphash
     (lambda (key entry)
       (when (and (not found)
                  (seq-some (lambda (path)
                              (ks/papers--same-file-p path pdf bibfile))
                            (ks/papers--field-files entry)))
         (setq found (cons key entry))))
     entries)
    found))

(defun ks/papers--entry-for-doi (doi entries)
  "Return (KEY . ENTRY) for DOI in BibTeX ENTRIES."
  (let ((normalized (ks/papers--normalize-doi doi)) found)
    (when normalized
      (maphash
       (lambda (key entry)
         (when (and (not found)
                    (equal normalized
                           (ks/papers--normalize-doi
                            (ks/bibtex--field entry "doi"))))
           (setq found (cons key entry))))
       entries))
    found))

(defun ks/papers--normalized-title (title)
  "Normalize TITLE for conservative duplicate detection."
  (downcase (string-trim (replace-regexp-in-string
                          "[[:space:]]+" " "
                          (ks/bibtex--plain-field title)))))

(defun ks/papers--entry-for-record (record entries)
  "Find an existing BibTeX entry matching metadata RECORD."
  (or (ks/papers--entry-for-doi (ks/papers--json-get 'doi record) entries)
      (let ((title (ks/papers--normalized-title
                    (ks/papers--json-get 'title record)))
            (author (ks/bibtex--first-author-slug
                     (ks/papers--json-get 'author record)))
            found)
        (when (and (not (string-empty-p title)) author)
          (maphash
           (lambda (key entry)
             (when (and (not found)
                        (equal title
                               (ks/papers--normalized-title
                                (ks/bibtex--field entry "title")))
                        (equal author
                               (ks/bibtex--first-author-slug
                                (ks/bibtex--field entry "author"))))
               (setq found (cons key entry))))
           entries))
        found)))

(defun ks/papers--read-bibliography (file)
  "Parse BibTeX FILE and return its entries hash table."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((entries (car (parsebib-parse-bib-buffer :expand-strings t))))
      (unless (hash-table-p entries)
        (user-error "Could not parse bibliography file: %s" file))
      entries)))

(defun ks/papers--candidate-label (record)
  "Create a completion label for metadata RECORD."
  (format "[%s%s] %s — %s — %s — DOI %s"
          (or (ks/papers--json-get 'source record) "API")
          (if (numberp (ks/papers--json-get 'match-score record))
              (format "; match %d" (ks/papers--json-get 'match-score record))
            "")
          (or (ks/papers--json-get 'title record) "(no title)")
          (or (ks/papers--json-get 'author record) "author unknown")
          (or (ks/papers--json-get 'year record) "year unknown")
          (or (ks/papers--json-get 'doi record) "not supplied")))

(defun ks/papers--select-record (records context)
  "Let the user select one of metadata RECORDS for CONTEXT.
CONTEXT is normally a PDF path, but may be a title search string."
  (when records
    (let* ((choices (mapcar (lambda (record)
                              (cons (ks/papers--candidate-label record) record))
                            records))
           (label (completing-read
                   (format "Metadata match for %s: "
                           (if (and (stringp context) (file-exists-p context))
                               (file-name-nondirectory context)
                             context))
                   (mapcar #'car choices) nil t)))
      (cdr (assoc label choices)))))

(defun ks/papers--record-put (record key value)
  "Set KEY to VALUE in metadata RECORD and return RECORD."
  (let ((cell (assq key record)))
    (if cell (setcdr cell value)
      (setq record (append record (list (cons key value)))))
    record))

(defun ks/papers--complete-record (record)
  "Prompt for essential metadata absent from RECORD and return a copy."
  (let* ((record (copy-tree record))
         (entry-type (ks/papers--json-get 'entry-type record))
         (title (ks/papers--json-get 'title record))
         (author (ks/papers--json-get 'author record))
         (year (ks/papers--json-get 'year record))
         (venue-field (cond ((equal entry-type "article") 'journal)
                            ((member entry-type '("inproceedings" "incollection"))
                             'booktitle)))
         (venue (and venue-field (ks/papers--json-get venue-field record))))
    (unless (and (stringp title) (not (string-empty-p (string-trim title))))
      (setq title (read-string "Paper title (required): ")))
    (unless (and (stringp author) (not (string-empty-p (string-trim author))))
      (setq author (read-string "Authors (BibTeX 'and' separated; optional): ")))
    (when (and author
               (equal (ks/papers--json-get 'source record) "DataCite"))
      (setq author
            (read-string (format "Authors (RET keeps %s): " author)
                         nil nil author)))
    (unless (and (stringp year) (not (string-empty-p (string-trim year))))
      (setq year (read-string "Publication year (optional): ")))
    (when (and venue-field
               (not (and (stringp venue) (not (string-empty-p (string-trim venue))))))
      (setq venue (read-string
                   (if (eq venue-field 'journal)
                       "Journal (optional; e.g. Integers): "
                     "Proceedings/book title (optional): ")))
      (unless (string-empty-p (string-trim venue))
        (setq record (ks/papers--record-put record venue-field venue))))
    (unless (string-empty-p (string-trim title))
      (setq record (ks/papers--record-put record 'title (string-trim title))))
    (unless (string-empty-p (string-trim author))
      (setq record (ks/papers--record-put record 'author (string-trim author))))
    (unless (string-empty-p (string-trim year))
      (setq record (ks/papers--record-put record 'year (string-trim year))))
    (when (member entry-type '("article" "inproceedings" "incollection"))
      (dolist (field '((volume . "Volume")
                       (number . "Issue/article number")
                       (pages . "Pages/article number")))
        (unless (ks/papers--json-get (car field) record)
          (let ((value (read-string (format "%s (optional): " (cdr field)))))
            (unless (string-empty-p (string-trim value))
              (setq record (ks/papers--record-put
                            record (car field) (string-trim value))))))))
    (when (and (null (ks/papers--json-get 'url record))
               (ks/papers--json-get 'doi record))
      (setq record (ks/papers--record-put
                    record 'url
                    (concat "https://doi.org/"
                            (ks/papers--json-get 'doi record)))))
    (when (string-empty-p (or (ks/papers--json-get 'title record) ""))
      (user-error "A title is required; this PDF was not imported"))
    record))

(defun ks/papers--bibtex-fields (record &optional pdf)
  "Return ordered BibTeX fields for metadata RECORD and optional local PDF."
  (let* ((entry-type (ks/papers--json-get 'entry-type record))
         (container-field (if (equal entry-type "article") "journal" "booktitle"))
         (container-value (or (ks/papers--json-get
                               (intern container-field) record)
                              (and (equal entry-type "book")
                                   (ks/papers--json-get 'publisher record))))
         (fields (list (cons "author" (ks/papers--json-get 'author record))
                       (cons "title" (ks/papers--json-get 'title record))
                       (cons container-field container-value)
                       (cons "year" (ks/papers--json-get 'year record))
                       (cons "volume" (ks/papers--json-get 'volume record))
                       (cons "number" (ks/papers--json-get 'number record))
                       (cons "pages" (ks/papers--json-get 'pages record))
                       (cons "doi" (ks/papers--json-get 'doi record))
                       (cons "url" (ks/papers--json-get 'url record))
                       (cons "publisher"
                             (unless (and (equal entry-type "article")
                                          (equal (ks/papers--json-get 'source record)
                                                 "DataCite"))
                               (ks/papers--json-get 'publisher record)))
                       (cons "file" (and pdf (file-truename pdf))))))
    (seq-filter (lambda (field)
                  (and (stringp (cdr field))
                       (not (string-empty-p (string-trim (cdr field))))))
                fields)))

(defun ks/papers--format-bibtex-entry (entry-type key fields)
  "Format ENTRY-TYPE, KEY, and FIELDS as a BibTeX entry string."
  (format "@%s{%s,\n%s\n}"
          entry-type key
          (mapconcat (lambda (field)
                       (format "  %s = {%s}"
                               (car field)
                               (replace-regexp-in-string
                                "[\r\n]+" " " (string-trim (cdr field)))))
                     fields ",\n")))

(defun ks/papers--show-import-preview (file record key entry)
  "Display a preview for optional PDF FILE and BibTeX ENTRY."
  (with-output-to-temp-buffer "*Papers bibliography import preview*"
    (princ (format "PDF: %s\nMetadata source: %s\nDOI: %s\n\n"
                   (or file "(not attached)")
                   (or (ks/papers--json-get 'source record) "user/API")
                   (or (ks/papers--json-get 'doi record) "none")))
    (princ (format "Suggested citekey: %s\n\n" key))
    (princ entry)
    (princ (if file
               "\n\nThe PDF path is stored in the BibTeX `file' field. Nothing is saved until you confirm."
             "\n\nNo PDF is attached. Nothing is saved until you confirm."))))

(defun ks/papers--append-bibtex-entry (bibfile key entry)
  "Append ENTRY with KEY to BIBFILE and save after safety checks."
  (unless (file-writable-p bibfile)
    (user-error "Bibliography file is not writable: %s" bibfile))
  (let ((buffer (find-file-noselect bibfile)))
    (with-current-buffer buffer
      (when buffer-read-only
        (user-error "Bibliography buffer is read-only: %s" bibfile))
      (when (buffer-modified-p)
        (user-error "Save or revert the modified bibliography buffer first"))
      (when (ks/google-books--key-exists-p bibfile key)
        (user-error "BibTeX key already exists: %s" key))
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (insert "\n" entry "\n")
      (save-buffer))))

(defun ks/papers--org-roam-note-exists-p (key)
  "Return non-nil when Org-roam already has a note for citekey KEY."
  (when (fboundp 'org-roam-node-from-ref)
    (condition-case nil
        (org-roam-node-from-ref (concat "@" key))
      (error nil))))

(defun ks/papers--maybe-open-org-roam-note (key)
  "Ask whether to open an existing or create a new Org-roam note for KEY."
  (let ((exists (ks/papers--org-roam-note-exists-p key)))
    (when (yes-or-no-p
           (if exists
               (format "Org-roam node already exists for %s; open it? " key)
             (format "Create an Org-roam node for %s now? " key)))
      (if (fboundp 'citar-open-notes)
          (condition-case err
              (citar-open-notes (list key))
            (error
             (message "Bibliography entry is saved, but Citar note action failed: %s"
                      (error-message-string err))))
        (message "Bibliography entry is saved; Citar is unavailable, so no note was opened or created")))))

(defun ks/papers--search-by-title (title)
  "Search Crossref and DataCite for TITLE, allowing an alternate query.
Return ranked metadata records, or nil if the user cancels after no results."
  (let ((query title)
        records
        done)
    (setq ks/papers--search-diagnostics nil)
    (while (and (null records) (not done))
      (setq records
            (ks/papers--search-records
             query nil (list (cons 'title query))))
      (when (null records)
        (let ((alternate
               (read-string
                "No candidates. Alternate title/keywords (empty cancels): ")))
          (if (string-empty-p (string-trim alternate))
              (setq done t)
            (setq query (string-trim alternate))
            (setq ks/papers--search-diagnostics nil)))))
    records))

(defun ks/papers--read-optional-pdf ()
  "Ask whether to attach a local PDF and return its true path or nil."
  (when (yes-or-no-p "Attach a local PDF file to this bibliography entry? ")
    (let* ((papers-directory (expand-file-name ks/papers-directory))
           (directory (if (file-directory-p papers-directory)
                          papers-directory default-directory))
           (file (read-file-name "PDF file: " directory nil t)))
      (unless (and (file-regular-p file)
                   (string-match-p "\\.pdf\\'" (downcase file)))
        (user-error "Please select an existing PDF file"))
      (file-truename file))))

(defun ks/papers--append-selected-record (record bibfile)
  "Complete and append selected metadata RECORD to BIBFILE.
The user previews and confirms the entry; a local PDF and Org-roam note
are optional.  Return `imported' or `skipped'."
  (let* ((record (ks/papers--complete-record record))
         (entries (ks/papers--read-bibliography bibfile))
         (duplicate (ks/papers--entry-for-record record entries)))
    (if duplicate
        (progn
          (message "Bibliography already has matching item %s; not adding a duplicate"
                   (car duplicate))
          'skipped)
      (let* ((pdf (ks/papers--read-optional-pdf))
             (key-entry (delq nil
                              (list (when (ks/papers--json-get 'author record)
                                      (cons "author"
                                            (ks/papers--json-get 'author record)))
                                    (cons "title"
                                          (ks/papers--json-get 'title record))
                                    (when (ks/papers--json-get 'year record)
                                      (cons "year"
                                            (ks/papers--json-get 'year record))))))
             (default-key
              (ks/bibtex--unique-key
               (ks/bibtex--suggest-key key-entry)
               nil (ks/google-books--existing-keys bibfile)))
             (key (downcase (read-string "BibTeX key: " default-key)))
             (fields (ks/papers--bibtex-fields record pdf))
             (entry (ks/papers--format-bibtex-entry
                     (ks/papers--json-get 'entry-type record) key fields)))
        (unless (string-match-p "\\`[[:alnum:]_./+-]+\\'" key)
          (user-error "Invalid BibTeX key: %s" key))
        (when (ks/google-books--key-exists-p bibfile key)
          (user-error "BibTeX key already exists: %s" key))
        (ks/papers--show-import-preview pdf record key entry)
        (if (yes-or-no-p
             (format "Append %s (%s) to %s? "
                     (ks/papers--json-get 'title record)
                     (or (ks/papers--json-get 'year record) "year unknown")
                     bibfile))
            (progn
              (ks/papers--append-bibtex-entry bibfile key entry)
              (message "Added %s to %s" key bibfile)
              (ks/papers--maybe-open-org-roam-note key)
              'imported)
          (message "Import cancelled for %s"
                   (ks/papers--json-get 'title record))
          'skipped)))))

(defun ks/papers-add-to-bibliography-by-title (title)
  "Search scholarly metadata by TITLE and add the selected paper.
Crossref and DataCite candidates are ranked for the entered title.  You
review missing fields, the generated citekey, and a BibTeX preview before
anything is appended.  This command does not depend on PDF text extraction
or gptel; attaching a local PDF and creating an Org-roam note are optional."
  (interactive "sPaper title: ")
  (setq title (string-trim title))
  (when (string-empty-p title)
    (user-error "Paper title is required"))
  (let ((bibfile (expand-file-name ks/google-books-bibliography)))
    (unless (file-readable-p bibfile)
      (user-error "Bibliography file not readable: %s" bibfile))
    (unless (file-writable-p bibfile)
      (user-error "Bibliography file not writable: %s" bibfile))
    (let ((records (ks/papers--search-by-title title)))
      (if (null records)
          (progn
            (message "No metadata candidates found for: %s" title)
            'skipped)
        (let ((selected (ks/papers--select-record records title)))
          (ks/papers--append-selected-record selected bibfile))))))

(global-set-key (kbd "C-c P") #'ks/papers-add-to-bibliography-by-title)

(defun ks/papers--process-pdf (file bibfile)
  "Process one unregistered PDF FILE against BIBFILE.
Return `imported' or `skipped'."
  (let* ((entries (ks/papers--read-bibliography bibfile))
         (file-match (ks/papers--entry-for-file file bibfile entries)))
    (if file-match
        (progn
          (message "Already linked in BibTeX as %s: %s"
                   (car file-match) (file-name-nondirectory file))
          'skipped)
      (let* ((text (ks/papers--extract-pdf-text file))
             (doi (ks/papers--extract-doi text))
             (doi-match (and doi (ks/papers--entry-for-doi doi entries))))
        (if doi-match
            (progn
              (message "DOI already exists as %s; not adding a duplicate: %s"
                       (car doi-match) (file-name-nondirectory file))
              'skipped)
          (let* ((hints (unless doi (ks/papers--gptel-hints text file)))
                 (search-doi (or doi (ks/papers--json-get 'doi hints)))
                 (query (or (ks/papers--json-get 'title hints)
                            (ks/papers--search-query-from-text text)))
                 (records (ks/papers--search-records query search-doi hints)))
            (unless records
              (let ((manual-query
                     (read-string
                      (format "No metadata match for %s; search title/author: "
                              (file-name-nondirectory file))
                      (or (ks/papers--json-get 'title hints)
                          (file-name-base file)))))
                (unless (string-empty-p (string-trim manual-query))
                  (setq records (ks/papers--search-records manual-query)))))
            (if (null records)
                (progn
                  (message "No metadata candidate found; skipped %s"
                           (file-name-nondirectory file))
                  'skipped)
              (let* ((selected (ks/papers--select-record records file))
                     (record (ks/papers--complete-record selected))
                     (latest-entries (ks/papers--read-bibliography bibfile))
                     (duplicate (ks/papers--entry-for-record record latest-entries)))
                (if duplicate
                    (progn
                      (message "Bibliography already has matching item %s; skipped %s"
                               (car duplicate) (file-name-nondirectory file))
                      'skipped)
                  (let* ((key-entry (delq nil
                                          (list (when (ks/papers--json-get 'author record)
                                                  (cons "author"
                                                        (ks/papers--json-get 'author record)))
                                                (cons "title"
                                                      (ks/papers--json-get 'title record))
                                                (when (ks/papers--json-get 'year record)
                                                  (cons "year"
                                                        (ks/papers--json-get 'year record))))))
                         (default-key
                          (ks/bibtex--unique-key
                           (ks/bibtex--suggest-key key-entry)
                           nil (ks/google-books--existing-keys bibfile)))
                         (key (downcase (read-string "BibTeX key: " default-key)))
                         (fields (ks/papers--bibtex-fields record file))
                         (entry (ks/papers--format-bibtex-entry
                                 (ks/papers--json-get 'entry-type record)
                                 key fields)))
                    (unless (string-match-p "\\`[[:alnum:]_./+-]+\\'" key)
                      (user-error "Invalid BibTeX key: %s" key))
                    (when (ks/google-books--key-exists-p bibfile key)
                      (user-error "BibTeX key already exists: %s" key))
                    (ks/papers--show-import-preview file record key entry)
                    (if (yes-or-no-p (format "Append %s to %s? " key bibfile))
                        (progn
                          (ks/papers--append-bibtex-entry bibfile key entry)
                          (message "Added %s for %s" key
                                   (file-name-nondirectory file))
                          (ks/papers--maybe-open-org-roam-note key)
                          'imported)
                      (message "Import cancelled for %s"
                               (file-name-nondirectory file))
                      'skipped)))))))))))

(defun ks/bibtex-import-unregistered-papers ()
  "Find PDFs in `ks/papers-directory' not yet represented in the bibliography.
Extract opening-page text with pdftotext (no OCR).  If no DOI is found,
offer consent-based gptel extraction of structured search hints, then search
Crossref and DataCite by DOI/title and rank candidates.  Append only metadata
selected and confirmed by the user; a Citar Org-roam note can be opened or
created for each newly imported record."
  (interactive)
  (let* ((directory (expand-file-name ks/papers-directory))
         (bibfile (expand-file-name ks/google-books-bibliography))
         (files (and (file-directory-p directory)
                     (directory-files-recursively directory "\\.pdf\\'")))
         (files (delete-dups (mapcar #'file-truename files)))
         (imported 0)
         (skipped 0)
         (failed 0))
    (unless (file-directory-p directory)
      (user-error "Papers directory not found: %s" directory))
    (unless (file-readable-p bibfile)
      (user-error "Bibliography file not readable: %s" bibfile))
    (unless (file-writable-p bibfile)
      (user-error "Bibliography file not writable: %s" bibfile))
    (if (null files)
        (message "No PDFs found under %s" directory)
      (dolist (file (sort files #'string<))
        (condition-case err
            (if (eq (ks/papers--process-pdf file bibfile) 'imported)
                (setq imported (1+ imported))
              (setq skipped (1+ skipped)))
          (error
           (setq failed (1+ failed))
           (message "Could not process %s: %s"
                    (file-name-nondirectory file)
                    (error-message-string err)))))
      (message "Papers import finished: %d added, %d skipped, %d failed"
               imported skipped failed))))
(defun ks-get-books (title)
  (let ((len (/ (length title) 2)))
    (s-lines (shell-command-to-string
              (s-lex-format "find ~/myspace/Book | agrep -E ${len} \"${title}\"")))))

(defun ks-get-bibtex-title (bibkey)
  (let* ((key bibkey)
         (hs (gethash key (parsebib-collect-entries)))
         (value (cdr (assoc "title" hs)))
         (title (s-chop-prefix "{" (s-chop-suffix "}" value)))
         )
    title))

(defun ks-get-path-of-book (title)
  (require 'helm)
  (let ((books (ks-get-books title)))
    (helm :sources (helm-build-sync-source "books"
                                           :candidates books
                                           :fuzzy-match t)
          :buffer "*helm books*")))

(defun ks-init-bib-pdf (start end)
  (interactive "r")
  (let* ((bibkey (buffer-substring-no-properties start end))
         (title (ks-get-bibtex-title bibkey))
         (path (ks-get-path-of-book title))
         )
    (ks-make-bibtex-symbolic-link bibkey path)))
(provide 'ks-bibliography)
;; Kept for compatibility with code that previously required bibtex-rekey.
(provide 'bibtex-rekey)
;;; bibliography.el ends here
