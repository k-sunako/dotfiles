# dotfiles

個人用の設定ファイルを管理するリポジトリです。ここでは、特に Emacs 設定と書誌情報ユーティリティの導入方法を説明します。その他の設定メモは [README.org](README.org) も参照してください。

## 配置

この構成では、リポジトリを `~/repos/dotfiles` に置き、ホームディレクトリの `~/.emacs.d` をリポジトリ内の `.emacs.d` へシンボリックリンクします。

```text
~/.emacs.d -> ~/repos/dotfiles/.emacs.d
```

Emacs 設定のソースは `.emacs.d/myinit.org` です。`.emacs.d/init.el` が Org Babel 経由でこれを読み込みます。設定を編集するときは `myinit.org` を編集してください。

### 初回導入

リポジトリをまだ clone していない場合は、配置先をそろえて clone します。`REPOSITORY_URL` はこのリポジトリの実際の clone URL に置き換えてください。

```sh
mkdir -p "$HOME/repos"
git clone "REPOSITORY_URL" "$HOME/repos/dotfiles"
```

次に、`~/.emacs.d` がまだ存在しない場合に限り、リンクを作ります。

```sh
ln -s "$HOME/repos/dotfiles/.emacs.d" "$HOME/.emacs.d"
```

既に `~/.emacs.d` がある場合は、先にリンク先や中身を確認してください。既存設定を残したい場合はバックアップしてから置き換えます。例えば、バックアップ名を確認したうえで次のように移動できます。

```sh
mv "$HOME/.emacs.d" "$HOME/.emacs.d.backup.$(date +%Y%m%d%H%M%S)"
ln -s "$HOME/repos/dotfiles/.emacs.d" "$HOME/.emacs.d"
```

リンクが意図した場所を指しているか確認します。

```sh
ls -ld "$HOME/.emacs.d"
readlink -f "$HOME/.emacs.d"
```

初回起動時は設定に記載されたパッケージの取得・セットアップのため、ネットワーク接続が必要になる場合があります。

## 書誌情報用 Elisp

書誌関連の自作関数の実体は `.emacs.d/lisp/bibliography.el` にまとめています。設定から読み込むため、`.emacs.d` 内には次の相対シンボリックリンクがあります。

```text
.emacs.d/bibliography.el -> lisp/bibliography.el
.emacs.d/bibtex-rekey.el -> bibliography.el   # 旧ファイル名との互換用
```

ホームディレクトリ側では、上記のリンクを含む `.emacs.d` ディレクトリ全体が `~/repos/dotfiles/.emacs.d` を指します。そのため、通常は書誌情報用リンクを個別にホームディレクトリへ作る必要はありません。リンクを復元する場合は、`.emacs.d` 内で対象パスがまだ存在しないことを確認してから作成してください。

```sh
cd "$HOME/repos/dotfiles/.emacs.d"
ln -s lisp/bibliography.el bibliography.el
ln -s bibliography.el bibtex-rekey.el
```

`myinit.org` は `bibliography.el` を次のように読み込みます。

```elisp
(load (expand-file-name "bibliography.el" user-emacs-directory) nil t)
```

### 主な使い方

- `C-c b` — Citar で引用を挿入します。Org バッファでの引用表示とエクスポートは CSL の設定に従います。
- `C-c B` — Google Books をタイトルまたは ISBN で検索し、選んだ書誌情報を BibTeX に追加します。新規項目のcitekeyには `surnameYEAR-short-title`（例: `kotani1997-measure-probability`）を初期入力し、既存キーと衝突する場合は `-2`, `-3` を付けます。重複確認や出版社情報の確認も行います。
- `C-c P` / `M-x ks/papers-add-to-bibliography-by-title` — 論文タイトルで Crossref / DataCite を検索します。候補を選んで不足項目を補い、citekey と BibTeX プレビューを確認してから追加します。候補がないときは別のタイトル・キーワードで再検索できます。PDF の添付と Org-roam ノートの作成／オープンは任意です。この方法は PDF 抽出や gptel に依存しません。
- `M-x ks/bibtex-import-unregistered-papers` — `~/myspace/Papers` 以下を再帰的に走査し、書誌情報が未登録のPDFを取り込みます。先頭2ページを `pdftotext` で抽出します（OCRなし）。DOIがなければ、gptelで題名・著者・年・掲載誌などの検索ヒントを抽出するか確認します。許可した場合だけ、抽出テキストの最大12,000文字を設定済みのgptelプロバイダーへ送ります。gptelの出力はAPI検索・候補順位付けにのみ使い、BibTeXの確定値にはしません。Crossref / DataCiteを検索し、DataCiteでは題名フィールドも検索、候補は題名・著者・年・掲載誌の一致度で並べます。gptelを使わない／失敗した場合は通常のテキスト検索へ戻ります。候補とBibTeXプレビューを確認して追加し、不足情報は必要に応じて入力します。PDF絶対パスは `file` 欄に記録し、既存PDF・DOI・同一タイトルと第一著者の重複を防ぎます。追加後はOrg-roamノードを開く／作成するか確認します。`pdftotext` とネットワーク接続が必要です。設定は `ks/papers-use-gptel-for-metadata` で切り替えられます。
- `M-x ks/bibtex-rekey-entry-at-point` — `bibtex-mode` の `.bib` バッファでエントリ内に point を置いて実行します。citekey と参照箇所のプレビューを確認した後に更新し、変更バッファは自動保存しません。確認してから `C-x s` で保存してください。
- `M-x ks-init-bib-pdf` — 既存の PDF リンク補助です。Helm と `my-ref-pdfs` の設定が必要です。

citekey の参照検索には `ripgrep`（`rg`）を使います。標準の検索対象は `~/myspace/org-roam` と `~/myspace/snowfox.site/articles` の Org、TeX、Markdown、RST、テキストファイルです。必要に応じて `ks/bibtex-rekey-search-roots` を変更してください。別の `.bib` ファイル内にある `crossref` 参照や citekey 名の PDF シンボリックリンクは自動更新しません。

### 各自の書誌・秘密情報

書誌データや API キーはこのリポジトリに含めません。現在の設定では書誌ファイルを `~/myspace/Bibliography/references.bib` としています。異なる場所を使う場合は、`.emacs.d/myinit.org` の Citar 設定と `.emacs.d/lisp/bibliography.el` の `ks/google-books-bibliography` を合わせて変更してください。

Google Books の `C-c B` を使う場合は、`ks/google-books-api-file` が指す**リポジトリ外のローカルファイル**に API キーを設定してください。キーやそのファイルを dotfiles リポジトリへ追加・コミットしないでください。
