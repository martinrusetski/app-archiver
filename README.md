# App Archiver

A Mac app that moves a big app or game, along with its settings, data and caches, into a single archive to free up disk space. Later it puts everything back exactly as it was, with the same paths, owners, permissions, flags, extended attributes, ACLs, timestamps, hard links and sparse files.

It handles ordinary apps, Steam games and CrossOver bottles. Archives can go to any folder, including one on an external drive or one that iCloud Drive, Dropbox or Google Drive syncs.

The design notes are in [docs/spec.md](docs/spec.md).

## Install

App Archiver runs on macOS 14 or later, on Macs with Apple silicon.

With Homebrew:

```bash
brew tap martinrusetski/tap
brew trust martinrusetski/tap
brew install --cask martinrusetski/tap/app-archiver
```

Or download the DMG from the [latest release](https://github.com/martinrusetski/app-archiver/releases/latest) and drag App Archiver to Applications.

App Archiver is signed but not notarized by Apple, so macOS blocks the downloaded copy the first time you open it. Go to System Settings › Privacy & Security and click **Open Anyway**, or run this in Terminal (Homebrew does it for you):

```bash
xattr -dr com.apple.quarantine "/Applications/App Archiver.app"
```

The second time you open App Archiver, it asks whether to check for updates automatically. **App Archiver › Check for Updates** checks right away, and Settings has the switch.

## Build

Building needs Xcode 26 or later, for the app icon.

```bash
scripts/build-app.sh
```

This builds `build/App Archiver.app` with its helper inside, plus the command-line tool at `build/apparchiver`. It signs them with your Apple Development certificate, or with the identity in `SIGNING_IDENTITY`. Without a certificate the build is signed ad hoc and the helper won't work.

`scripts/make-dmg.sh` builds the app and packs it into `build/AppArchiver-vX.Y.Z.dmg`, the same way a release does.

Run the tests with:

```bash
swift test
```

The round-trip tests build a folder full of awkward cases (locked files, deny-delete ACLs, hard links, clones, sparse files, very long paths, decomposed Unicode names), archive it, delete it, restore it and compare the before and after.

To release, run this on main with everything committed:

```bash
scripts/release.sh patch        # or minor, major, or a version such as 0.6.0
```

It runs the tests, drafts release notes from the commits since the last release and opens them in your editor, then sets `VERSION`, commits, tags and pushes. The release workflow builds the app, signs it with the Apple Development certificate in the repository's secrets, and publishes the DMG, then the appcast Sparkle reads, then the Homebrew cask. The script waits for it and checks all three. `--dry-run` runs the checks and shows the notes without changing anything, and `--notes FILE` takes the notes from a file. Running the workflow by hand on GitHub only builds and checks the DMG.

## Using the app

The main window lists every app on your Mac, plus the ones that exist only in archives. You can sort by size or by when each app was last opened, so the big apps you don't use rise to the top. The list updates by itself when you install or remove an app, a Steam game or a bottle; the toolbar shows how far it has got.

Select an app to see what belongs to it in the panel on the right. App Archiver searches `~/Library` and `/Library` for files named after the app, its bundle ID or its developer, and ticks the ones it's sure about. Caches and guesses start unticked. You can tick, untick or add folders, and it remembers your choices.

Click **Archive** to review what will be saved and choose a folder. The default folder is set in Settings, which also lists every folder App Archiver looks in for archives. Add a folder there, such as one on an external drive, or remove one you no longer use. Removing a folder only stops listing its archives. App Archiver writes the archive, reads it back to check it, and, if you ask it to, moves the originals to the Trash. To get the app back, select it and click **Restore**.

When the originals go to the Trash, App Archiver can leave a shortcut where the app was: a small app with the same name and the app's icon in gray with an archive badge, so the Dock, Launchpad and Spotlight still find it and it's clear the app isn't here. Opening the shortcut opens App Archiver at the app's archive, ready to restore. Turn it on with **Leave a shortcut where the app was** in the archive sheet, or add one later from an archived app's details. A restore replaces the shortcut with the app. Steam games and iOS apps don't get one.

The shortcut has its own bundle ID, so the App Store, updaters and other apps don't take it for the real app. It only opens App Archiver: double-clicking a document the app opened, or a link it handled, doesn't reach it.

Select several apps with Command-click or Shift-click to archive them together. The review sheet lists each one, says which can't be archived right now and why, and archives the rest one after another.

Archives, restores and checks can be cancelled until the point where files start moving into place or to the Trash. The Mac doesn't go to sleep while one runs.

**File › Check All Archives** reads every archive back and checks it, oldest check first. Each archive shows when it was last checked, and a damaged one is marked. **File › Move Older Archives to Trash** keeps each app's newest intact archive and moves the older ones to the Trash.

App Archiver never deletes anything permanently. Originals go to the Trash in one folder named after the app, so you can still recover them until you empty the Trash.

### Permissions

Reading other apps' data needs Full Disk Access (System Settings › Privacy & Security). Apps it can't fully read show a lock in the list.

Files under `/Library` or owned by root need admin rights. App Archiver uses a small helper for those. Install it in Settings › Helper, then allow it in System Settings › General › Login Items & Extensions. A few apps also need the helper to have Full Disk Access. The review sheet tells you when, and opens the settings for you.

App Archiver connects to the internet only to check for updates, on GitHub. It sends nothing about your apps or files.

## Command-line tool

Homebrew puts `apparchiver` on your PATH. Otherwise it's at `/Applications/App Archiver.app/Contents/MacOS/apparchiver`, or `build/apparchiver` after a build.

```bash
apparchiver scan
apparchiver plan "Some Game"
apparchiver archive "Some Game" --to /Volumes/External/Archives
apparchiver restore "/Volumes/External/Archives/Some Game.apparchive"
```

Useful options:

- `archive --delete-originals` moves the originals to the Trash after the check passes. Add `--shortcut` to leave a shortcut where the app was.
- `shortcuts` lists archived apps and whether each has a shortcut. `shortcuts --add` leaves one for every archived app that can have one, and `--refresh` makes existing ones again, such as after an update.
- `restore --root FOLDER` restores into another folder instead of the original paths, for a trial run.
- `verify ARCHIVE` checks an archive. Add `--against-disk` to compare it with the files on disk.
- `recover --apply` finishes or undoes an operation that a crash interrupted.

Run `apparchiver` with no arguments to see them all.

## Archive format

`Name.apparchive` is a folder that Finder shows as a single file. It contains:

- `Info.json`, which describes the app, its original paths and a SHA-256 hash for each part
- `manifest.aar`, the metadata of every file without the data
- `Icon.png`
- `data/part-0000`, `part-0001` and so on, each 1 GB

The parts are one Apple Archive stream split into pieces, so you can unpack an archive without App Archiver:

```bash
cat data/part-* | aa extract -d /path/to/folder
```

## Synced folders

When iCloud Drive, Dropbox or Google Drive removes an archive's local copy to save space, App Archiver doesn't download it just to show it in the list. Restore and Check download the missing parts, do their work, then let the service remove them again.

Dropbox and Google Drive folders have no Trash on the Mac, so App Archiver won't delete archives stored there. Delete those in Finder.

## Wine and iOS apps

A Wine app is a Mac app that carries Windows software with its own copy of Wine, as Sikarugir, Kegworks and Wineskin make them. App Archiver recognizes one by the Wine prefix inside it (`Contents/SharedSupport/prefix`) and archives the whole app. Some Wine apps and CrossOver bottles link Windows folders such as My Documents to your home folder, so a game's saves can end up outside them. App Archiver looks in those folders, and in My Games inside them, for folders named after the game, and lists them with its files to archive along with it. A folder named after the program the game starts, or the folder it's installed in, is ticked; one named like a folder the game made elsewhere, often its developer's name, is left for you to tick. App Archiver won't archive a Wine app or bottle while one of its Windows programs runs, even when CrossOver runs it from somewhere else. Only Sikarugir's apps have been tried so far.

iOS apps installed with PlayCover keep their data in a container of their own and settings in PlayCover's. The archive holds all of it: the app, its container, its launcher in `~/Applications/PlayCover`, and PlayCover's settings, keymaps and keychain for it. PlayCover has to be installed to run the app after a restore.

## Known limits

- An app modified after its developer signed it opens fine where it was installed, but macOS may refuse to open the restored copy. Restored files get a `com.apple.provenance` attribute that can't be removed, which makes macOS check the app's signature again. The review screen warns you about these apps. Apps signed only ad hoc, such as most Wine apps, aren't flagged: they open after a restore even when their files changed.
- Restores only work for the same user that made the archive, at the original paths. Those can be on another drive, which must be connected.
- Steam games need Steam to play after a restore. Steam's own archive leaves the games out, since they're listed on their own.
- Adobe, Microsoft Office, DaVinci Resolve, BlueStacks and Steam have their own rules (in `Sources/AppArchiverCore/Profiles/Families`). Folders shared across a vendor's apps, such as Adobe's licensing, are never archived or deleted.
