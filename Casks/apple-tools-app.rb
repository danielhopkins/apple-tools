cask "apple-tools-app" do
  version "26.1230.1"
  sha256 "1d332e7e2900df34241680b316f4f6bd2fc378527514b198e4e8b034bdef8e5a"

  url "https://github.com/danielhopkins/apple-tools/releases/download/v#{version}/AppleTools-#{version}.dmg"
  name "AppleTools"
  desc "Menu bar app that indexes your Apple data on a schedule and serves searches"
  homepage "https://github.com/danielhopkins/apple-tools"

  # 🛑 IT DOES NOT DEPEND ON THE FORMULA, AND IT DOES NOT CONFLICT WITH IT.
  #
  # The app carries everything it needs: the eight CLIs in `Contents/Helpers`,
  # `apple-notes` and its Python modules in `Contents/Resources/notes`, and
  # `index.py`, `vec` and the Core ML packages in `Contents/Resources/index`.
  # Nothing falls through to Homebrew any more.
  #
  # ⚠️ It deliberately puts NO binary on PATH, which is why the design doc's
  # `conflicts_with formula: "apple-tools"` is wrong here. The formula serves
  # the terminal. For `reminders`, `apple-calendar` and `apple-contacts` its
  # `apple` runs the copies in this bundle, because macOS keys those to the
  # app's bundle id, so they use the app's grants and do NOT ask again. The
  # formula's own copies are keyed to a path that changes with every version.
  depends_on macos: :sonoma

  app "AppleTools.app"

  # ⚠️ The app registers itself as a login item on first run, and disables the
  # `com.boulderhopkins.apple-index` launchd agent so the two never both bind
  # the search socket.
  uninstall launchctl: "com.boulderhopkins.apple-index",
            quit:      "com.boulderhopkins.apple-tools"

  # 🛑 `zap` REMOVES THE INDEX, NOT ITS KEY. The index holds the decoded
  # plaintext of every email. The key stays in the login Keychain, and it opens
  # the image in the Trash, or any backup of it. An old plain lab-index.db stays
  # readable in the Trash until you empty it.
  #
  # After the uninstall, you can delete the key. Then nobody can open the
  # encrypted image, unless a Keychain backup has the key. A plain lab-index.db
  # in the Trash or in a backup stays readable:
  #
  #   security delete-generic-password -s com.boulderhopkins.apple-tools.index -a index-vault
  #
  # `zap` KEEPS files.json, people.json, plugins.json and the folders plugins,
  # health and shopping. They hold settings and data of the user, and the
  # apple-tools formula uses them too, also without the app. model.json also
  # stays. It is the model that the user chose.
  #
  # The `mnt/` files are for a plain index that an older version wrote into the
  # bare mount folder. While the vault is mounted, these paths are in the vault,
  # and the Trash for them is also inside the encrypted image.
  zap delete: [
        "~/Library/Application Support/apple-tools/index.sock",
        "~/Library/Application Support/apple-tools/lab-index.db.lock",
        "~/Library/Application Support/apple-tools/tools.sock",
        "~/Library/Application Support/apple-tools/vault.lock",
        "~/Library/Preferences/com.boulderhopkins.apple-tools.plist",
      ],
      trash:  [
        "~/Library/Application Support/apple-tools/app-diagnostics.json",
        "~/Library/Application Support/apple-tools/app-grants.json",
        "~/Library/Application Support/apple-tools/app-login-item.json",
        "~/Library/Application Support/apple-tools/app-state.json",
        "~/Library/Application Support/apple-tools/daemon.log",
        "~/Library/Application Support/apple-tools/index.creating",
        "~/Library/Application Support/apple-tools/index.moving",
        "~/Library/Application Support/apple-tools/index.new.sparsebundle",
        "~/Library/Application Support/apple-tools/index.sparsebundle",
        "~/Library/Application Support/apple-tools/lab-index.db",
        "~/Library/Application Support/apple-tools/lab-index.db-journal",
        "~/Library/Application Support/apple-tools/lab-index.db-shm",
        "~/Library/Application Support/apple-tools/lab-index.db-wal",
        "~/Library/Application Support/apple-tools/logs",
        "~/Library/Application Support/apple-tools/mnt/daemon.log",
        "~/Library/Application Support/apple-tools/mnt/lab-index.db",
        "~/Library/Application Support/apple-tools/mnt/lab-index.db-journal",
        "~/Library/Application Support/apple-tools/mnt/lab-index.db-shm",
        "~/Library/Application Support/apple-tools/mnt/lab-index.db-wal",
      ]

  caveats <<~EOS
    AppleTools needs Full Disk Access, and macOS has no way for an app to ask
    for it. Add it by hand once:

      System Settings > Privacy & Security > Full Disk Access > +

    macOS restarts the app when you do. It then indexes every five minutes, on
    wake and on unlock, and answers searches on its socket.

    The app is self-contained. For the `apple` and `apple-index` commands in
    your own terminal, install the formula as well:

      brew install danielhopkins/formulae/apple-tools

    All five Claude skills ride inside the app. Link them into whichever Claude
    config dir you use:

      mkdir -p "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills"
      ln -sfn /Applications/AppleTools.app/Contents/Resources/skills/* \\
              "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/"

    The index holds the decoded plaintext of your mail. It lives in an AES-256
    disk image that only this app mounts. Once the index is in the encrypted
    vault, any program that runs as you can read it while the vault is open. The
    vault is open while AppleTools runs, and a normal quit closes it. The vault
    can stay open after a crash, a forced quit, or a quit that cannot close it,
    for example while another program uses the index. The index then stays
    readable until a later quit closes the vault, or until the Mac restarts.
    "Delete the Index" in the window removes it and its key.

    `brew uninstall --zap` removes the index but keeps its key. After it, check
    that the index is not still mounted:

      mount | grep apple-tools/mnt

    If that prints a line, your mail is still readable there. Detach it:

      hdiutil detach "$HOME/Library/Application Support/apple-tools/mnt"

    The detach fails while AppleTools or an index run uses the vault, and a quit
    can take about 30 seconds. If it fails, wait, make sure that AppleTools is
    closed, and try again.

    Only after the uninstall, you can also delete the key. Then nobody can open
    the encrypted image, in the Trash or in a backup, unless a backup of your
    Keychain has the key. A plain lab-index.db can still be read: one in the
    Trash, or one in a backup from before the move into the vault.

      security delete-generic-password -s com.boulderhopkins.apple-tools.index -a index-vault
  EOS
end
