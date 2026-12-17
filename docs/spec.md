# App Archiver spec

Status: draft 1, 2026-12-07. Milestones 1 (core and command-line tool), 2 (Mac app), 3 (iCloud Drive), 4 (native apps at user level) 5 (privileged helper and system paths) and 6 (big-app profiles) are built; see the README.

## Problem

Big apps and games take disk space I don't need while I'm not using them. Deleting them is easy. Getting them back exactly as they were is not: installers put files in several places, settings and saves live in `~/Library`, and Wine games keep everything inside bottles or wrapper bundles with non-standard layouts.

App Archiver moves an app and everything that belongs to it into one archive in any folder, such as one on an external drive or in iCloud Drive or Dropbox, frees the space, and later puts it all back with the same paths, owners, permissions, flags, extended attributes and timestamps.

## Scope

### In scope for v1

- Wine apps: app bundles that hold Windows software and its Wine prefix, such as Sikarugir wrappers.
- CrossOver bottles, which can be 20 GB or more.
- Native macOS apps, including big ones that install files under `/Library`: Adobe apps, Microsoft Office, DaVinci Resolve, BlueStacks.
- Steam games, with Steam's record that they're installed and their Workshop items, so Steam doesn't download them again.
- Destinations: any folder, including one on an external drive or one a sync service such as iCloud Drive, Dropbox or Google Drive keeps. A default folder is set in Settings; each archive can go elsewhere. Settings lists the folders the library scans, with the default first and each one's archive count; folders can be added, made the default, or removed, which only stops listing them and their archives.
- Restore on the same Mac, under the same user account, at the original paths.

### Out of scope

- Restoring to another Mac or another user account. The archive format records enough to add this later, but v1 doesn't rewrite paths.
- Anything specific to licence activation or activation tools. Files that hold licence state are archived like any other file. If activation also depends on something outside the archived files, the user activates again after restore.
- Keychain items. macOS doesn't let a third-party app export other apps' Keychain items without a prompt per item.
- Kernel extensions and system extensions. The app can archive their files but can't re-approve them. It shows a warning instead.

## Terms

- **Item.** One thing the user archives: a native app, a Wine app or a CrossOver bottle.
- **Path set.** Every file and folder that belongs to an item, as an explicit list of absolute paths.
- **Shared path.** A path that more than one installed item uses, such as `/Library/Application Support/Adobe/CEP`.
- **Profile.** A data file that describes where an app family keeps its files and which of them are shared.
- **Archive.** The stored copy of one item: a `.apparchive` document package.
- **Catalog.** The app's local database of items, archives and path ownership.

## User flows

### Archive

1. The user picks an item from the list of installed items, which shows size on disk.
2. The app builds the path set (see Discovery) and shows a review screen. It lists paths grouped by category with sizes, marks shared paths, and lists warnings about things the archive can't fully capture. The user can untick paths or add paths.
3. The user picks a destination and whether to delete the originals after archiving, which moves them to the Trash. Deleting is the point of the app, so it is the default, but it always needs one explicit confirmation that names the total size.
4. The app checks that the item isn't running and refuses to start if it is.
5. The app writes the archive to the destination, streaming (see Archive format and Streaming).
6. The app verifies the archive against the files on disk.
7. Only after verification passes, the app moves the originals to the Trash: one folder per archive, named after the item and the time, with each original at its full path inside it. It skips shared paths that another installed item still uses. The space is freed when the user empties the Trash.
8. If the user asked for one, the app leaves a shortcut where the app was (see Shortcuts).
9. The library lists the archive, and the item shows as archived.

### Restore

1. The user picks an archived item from the library.
2. Pre-flight checks: the destination is reachable, there is enough free space for the unpacked size, and no conflicting app is running.
3. The app checks for conflicts at each path:
   - Nothing there: restore.
   - Identical file there: skip.
   - Shared path with a newer file there: keep the newer file. This is the normal case when a shared Adobe component was updated by another app.
   - Different file there that isn't shared: ask, with "keep existing" as the default.
4. The app extracts into a staging folder, verifies it against the manifest, then moves each top-level path into place with a rename. A rename on the same volume costs no extra space and is close to atomic. A root on another drive, such as an app in `/Volumes/Games`, is copied there with Apple Archive into a hidden folder next to its target and then renamed into place, so it keeps everything the archive did. Before anything moves, the app checks that each such drive is connected and has room for its roots. A root on a drive that isn't connected stops the restore, since it would otherwise land in an empty folder of the drive's name in `/Volumes`.
5. Post-restore steps run (see Post-restore steps).
6. The app reports what it restored and lists any attribute it couldn't set.
7. The user chooses whether to keep the archive or delete it. Keeping it is the default.

### Shortcuts

A shortcut is a small app bundle App Archiver puts at an archived app's path, so the Dock, Launchpad and Spotlight keep showing the app. It's only for Mac app bundles whose bundle went to the Trash: not Steam games, which Steam would take for installed, nor PlayCover apps, whose path is inside PlayCover's container.

- It holds a copy of `AppArchiverShortcut`, a small program in App Archiver's bundle, and is signed ad hoc where it's made. Files made on this Mac aren't quarantined, so Gatekeeper runs it.
- Its Info.plist has the app's name, `LSUIElement`, and an `AppArchiverShortcut` dictionary with the archive's ID and path and the app's bundle ID. Its own bundle ID is `com.martinrusetski.apparchiver.shortcut.` plus the app's, so nothing that looks apps up by bundle ID mistakes it for the app.
- Its icon is the app's icon in gray, moved 30% toward mid gray, with an archive box badge in the bottom right corner, so it's clear the app isn't here. It's made from the picture the archive keeps, or the app's own icon if there's none. macOS 26 shrinks icons into a dark frame when any part is see-through or leaves the rounded square, so the icon stays opaque, the badge has no shadow, and it sits inside the square's corner curve.
- Opening it opens `apparchiver://restore?id=…&archive=…&shortcut=…` with the running App Archiver, or the copy macOS opens those links with. App Archiver finds the archive by ID, or failing that the newest intact archive of the app at that path. If the archive's folder isn't in the library yet, it adds it. If no archive is found, it offers to remove the shortcut.
- The scanner skips shortcuts. A restore treats one at a root as free: it renames the shortcut aside, puts the app in place, then deletes the shortcut, or renames it back if placing fails.
- Moving an app's last archive to the Trash removes its shortcut.
- A shortcut for an older archive, added from the app or with `apparchiver shortcuts --add`, makes any missing folders above it, as a restore would. It's refused when the archive puts back a folder the app is in, since the shortcut would make that folder exist and stop the restore. Apps with a copy installed elsewhere, by bundle ID, don't get one.
- Shortcuts are written with the user's own rights. The helper only places files from its staging folders, so a shortcut in a folder the user can't write isn't made, and the result says why.
- A bookmark made before the app went to the Trash resolves to the shortcut at the path, not to the app in the Trash: bookmarks try the path before the file ID. The Dock keeps each item's path, a bookmark and its bundle ID; how it uses them wasn't tested directly.

### Library

A list of archives with item name, icon, original size, archive size, date, destination, and whether the archive is available right now (its drive is connected). From here the user can restore, verify, reveal in Finder, or delete an archive.

Check All Archives checks every available archive, the longest unchecked first. Each check's date and result go in `Library.json`, keyed by archive ID, so a check never writes into the archive (which may sit in a synced folder). An archive whose last check failed shows as damaged and doesn't count as intact. An app's older archives are the ones older than its newest intact archive; Move Older Archives to Trash moves them to the Trash after one confirmation that names their total size.

## Discovery

Discovery builds the path set. It is the hardest part of the app and the part most likely to be wrong, so the review screen in the archive flow is required, not optional.

### Generic scanner

Used for any app in `/Applications` or `~/Applications` that no other profile matches (the `native` profile). Apps on the read-only system volume, such as Safari, are part of macOS and aren't listed.

1. Read the app's bundle ID, name, bundle name, display name and executable name from its Info.plist, and the team ID from its code signature. If the app sits in its own folder in `Applications` next to files it needs, as Adobe apps do with `Presets`, `Scripts` and `Plug-Ins`, that folder is the app's root instead of the bundle. The folder counts when it holds no other app and its name matches the app's, ignoring a trailing year. A folder of several apps, such as `Adobe Acrobat DC` with Acrobat and Distiller, isn't taken.
2. Search these folders in `~/Library`: `Application Support`, `Preferences` and `Preferences/ByHost`, `Containers`, `Group Containers`, `Application Scripts`, `Saved Application State`, `HTTPStorages`, `WebKit`, `Cookies`, `LaunchAgents`, `Caches` and `Logs`. Also search `Application Support`, `Preferences`, `Caches`, `Logs`, `LaunchAgents`, `LaunchDaemons` and `PrivilegedHelperTools` in `/Library`. Each folder is listed once per scan, so a plan doesn't read the folders again.
3. Confident matches, ticked on the review screen unless they're caches:
   - an entry named after the bundle ID, or the bundle ID followed by `.`, `-` or `_`
   - `group.<bundle ID>` in `Group Containers` and `Application Scripts`
   - in those two folders, `<team ID>.<anything>` when the rest is the bundle ID or a short group name such as `UBF8T346G9.Office`
   - in `Application Support`, `Preferences`, `Caches` and `Logs`, an entry with the app's name, bundle name or display name, ignoring case
   - a launch agent or daemon plist whose program is inside the app
4. Guesses, listed but unticked: entries named after the last part of the bundle ID, the executable name, the app name without spaces and hyphens, or the app name without a trailing year (`Adobe InDesign` for `Adobe InDesign 2026`, which other versions may share), and `<team ID>.` folders named after another app from the same developer (three or more dotted parts that don't start with this app's bundle ID). These names catch real data, but also forks and sibling apps: Tor Browser's executable is `firefox`, and Cardhop's group folder sits next to Fantastical's under the same team ID.
4a. Developer folders. Many developers keep each app's files in a folder inside one named after themselves, and the bundle ID spells it out: `org.macnativegames.botw` keeps its saves in `~/Library/Application Support/MacNativeGames/BotW`, Chrome (`com.google.Chrome`) its profile in `Google/Chrome`, and Unity games use `<Company>/<Product>`. In the folders searched by name, an entry whose name matches a middle part of the bundle ID, ignoring case, spaces and punctuation, is opened. A subfolder named after the app or the last part of the bundle ID is confident; one named after the executable is a guess. The developer folder itself and other apps' subfolders are left. Apps in a family skip this, since the family's rules know which subfolders are safe to take, such as Adobe's version folders inside `Adobe/After Effects`.
5. Installer receipts. For an app a `.pkg` installed, the receipt in `/var/db/receipts` lists every path the package put on disk. Paths outside the app from the app's own package are confident; paths from other packages of the same product (package IDs that share a prefix, such as `com.adobe.acrobat.DC.`) are guesses. Packages that install another app in `/Applications` are left out, since that app is an item of its own. A folder that also holds files no package of the product installed, such as `/Library/Application Support/Adobe`, isn't taken whole: the scanner looks inside it and lists only subfolders the product installed completely. Apple's own packages and system folders (`/System`, `/private`, `/usr` outside `/usr/local`) are never listed.
6. Paths under `/Library` are listed in the System category. Deleting and restoring them needs the helper.
7. Folders outside the Library, listed as guesses because they're often the user's own files:
   - Folders in `~/Documents` and `~/Games` (up to three levels deep) and right in the home folder whose names match the app's, ignoring case, spaces and punctuation, as `~/Documents/Engine/Savegames/CastleQuest2` for CASTLE QUEST 2. The scan lists folder names only, once per scan, and stops after 20,000 folders.
   - Folders the app's own data files mention: absolute paths, `file://` URLs, `~/` and `$HOME/` paths and bookmarks in its plists, JSON, INI-style text files and SQLite databases with their write-ahead logs, as the library folder Exodium keeps in `exodium.db-wal`. Only folders that exist in the home folder count; files, `~/Library`, `~/Applications`, app bundles and broad folders such as `~/Documents` itself don't. Plist keys for recent items (`NSRecentDocuments`, `NSNav…`, `NSOSP…`) are skipped. An app that mentions more than three folders is listing recent work, not where it keeps its files, so none are suggested. Reading stops after 3,000 entries or 16 MB per app, and skips files over 2 MB.
   - Reading an app's files takes up to a second for apps with a lot of data, so a refresh doesn't do it. The inspector, the review sheet and the command line do it for the item they show. A mentioned folder the user ticked stays in the plan either way.

`Internet Plug-Ins`, `Audio/Plug-Ins` and `Frameworks` are only found through receipts.

Caches are listed but unticked by default: they cost space and the app rebuilds them.

### Refreshing

The list shows the sizes the last refresh found as soon as the app opens, and a refresh runs in the background. It finds the items again and plans each one, four at a time at background priority, so macOS keeps the work on the efficiency cores. Walking every file of every path is most of the cost, so each path's walk is saved in `Scans.json` with the moment the refresh started in macOS's record of file system changes (FSEvents). The next refresh, at launch or from Refresh, reads the record from that moment and walks again only the paths with something inside changed, paths whose own date, inode or size changed, paths on other volumes and paths with unreadable files, since Full Disk Access or the helper changes those without changing a file. When the record can't say, because it was reset, has gaps, takes over a minute to read, or the last refresh was more than three days ago, everything is walked again. Planning an item when the user looks at it, or archives it, walks its paths fresh. Finished plans reach the list in batches, at most twice a second: each change to the list redraws and re-sorts it on the main thread, and per item that took longer than planning did. Reading an app's code signature for its team ID takes a few milliseconds, so the team ID is kept until the bundle, its Info.plist or its executables folder changes.

A refresh also starts by itself when an item is added, removed or renamed. The app watches the folders items are found in with an FSEvents stream and refreshes a second after the last change that matters: an entry at most the profile's search depth below one of those folders, or an app bundle within it, being created, removed or renamed. Changes inside an item don't count, since Wine apps write to their prefix while they run and apps update themselves, except in an item that appeared in the last ten minutes and may still be copying in. While an archive or restore runs the watcher is ignored; the operation refreshes when it ends. The toolbar shows a spinner with "Looking for apps…" while the items are found, then "Checking N of M" while they're planned.

### Categories

The review screen groups paths into:

- App: the bundle or bundles.
- Settings and app data.
- Caches.
- System: anything under `/Library`, ticked like app data. Deleting and restoring these needs the helper.
- Documents: user work such as Lightroom catalogues or Resolve project databases. Never ticked by default. Archiving an app should never quietly take the user's work with it. There is no separate category: a family either leaves documents out and says where they are (Lightroom Classic catalogues), or lists the folder that holds them as a guess with a reason that says so (Resolve's database).

A path another installed item uses is marked shared in whichever category it's in.

### Profiles

Two kinds of JSON files ship with the app, so adding one doesn't need a code change.

An item profile (`Profiles/*.json`) says what an item is and where to find it: Wine apps, CrossOver bottles, iOS apps installed with PlayCover, Steam games, and ordinary apps (`native`, the fallback). It has `searchRoots` and `searchDepth` (the scan doesn't look inside `.app`, `.bundle`, `.framework` and other bundles), `match.requiredPaths`, `include` and `optionalInclude` path patterns (`{item}`, `{name}`, `{home}`, `{bundleID}`, `{appID}` for Steam games; a pattern that needs a value the item lacks is skipped), `nameFromBundle` for bundles named after their bundle ID, which take the app's display name instead, `expectedExternalLinks`, `warnings` and `postRestore` steps.

A family (`Profiles/Families/*.json`) adds to the generic scanner for a vendor's big apps, whose layout it can't work out alone. A family has:

- `bundleIDs`: the apps it covers, with `*` and `?` as wildcards.
- `paths`: paths every app of the family uses. Each app claims them, so they're shared, archived with each app, and kept when deleting while another app of the family is installed.
- `apps`: per-app `paths` and `warnings`, by bundle ID. Several bundle IDs can share an entry, such as Acrobat and Distiller.
- `leave`: folders the family's apps never take, because the vendor's other products use them. Paths the family's own rules name inside them are still taken: PlayCover keeps its `Sources.plist` while its container, which also holds every game's files, is left alone.
- `claims`: paths only the family's rules may claim. Another app that matches them by name or team ID doesn't get them: Visual Studio Code shares Office's team ID.
- `warnings`: shown on the review screen.

Path patterns are absolute and support `{home}`, `{library}` (the system Library folder), `{name}`, `{version}`, `{major}` (the first part of the version, as in `Version {major}.0`), `{year}` (the year in the app's name or its folder's name, as in `Adobe Photoshop {year} Settings`), and `*` and `?` within a component. A path rule can set `guess`, `category` and `reason`. A pattern whose placeholder has no value, such as `{year}` for an app without one, matches nothing. Only paths that exist are listed.

After a family's rules apply, a guess above or inside a confident path is dropped: `~/Library/Preferences/Adobe InDesign` adds nothing once `Adobe InDesign/Version 21.0` is found.

Profiles for v1. Each family was checked against the installs on the development Mac, on 2026-12-07.

**Wine app** (`wine`). Matches an app bundle containing `Contents/SharedSupport/prefix/dosdevices`, the Wine prefix that Sikarugir, Kegworks and Wineskin wrappers keep there. The profile was called `sikarugir` and required `SikarugirSdk.framework` until 0.5.0; archives that name `sikarugir` are read as `wine`. Only Sikarugir wrappers were checked. The bundle holds the Wine engine (`Contents/SharedSupport/wine`) and the whole prefix, so the path set is the `.app` itself. Things checked on this Mac:

- The prefix has absolute symlinks, such as `dosdevices/z: -> /`. The archiver stores symlinks and never follows them, or it would try to archive the whole disk.
- `Info.plist` keys such as `Symlink My Pictures = $HOME/Pictures` make Wine user folders point into the real home folder. A game that saves into "My Documents" may write outside the bundle. The profile reads these keys, unless `Symlinks In User Folder` is off, and shows a warning naming the linked folders.
- Files in the prefix are owned by the user, group `admin`, often mode `777`. The archive keeps these modes as they are.
- The bundle is ad-hoc signed and the wrapper changes files inside itself while running, so the signature won't match the contents anyway. The archiver doesn't try to fix or re-check signatures.

**Wine saves** (`wineSaves`, for Wine apps and CrossOver bottles). The linked folders are the symlinks in `drive_c/users/*/` that lead into the home folder, plus the Info.plist links above. In each, and in `My Games` inside it, a folder is offered when its name, as lowercase letters and digits, matches a name from the item. The item's name, and the program and install folder from `Program Name and Path`, are sure matches and ticked. Folders the game made in `drive_c` and in `AppData/Local`, `LocalLow` and `Roaming`, often named after the developer, are guesses and left unticked. Names shorter than four characters and folders Wine, Windows and common runtimes make, such as `Microsoft` and `Temp`, never match.

**Running Wine programs.** Before archiving, the running check also finds processes whose `WINEPREFIX` is inside the item, and the wineserver of each prefix in it, whose working folder is `/private/tmp/.wine-<uid>/server-<device>-<inode>` of the prefix. CrossOver runs a bottle's programs with its own Wine from any folder, so their executable and working folder say nothing. macOS hides the environment of its own programs but not of Wine's.

**CrossOver bottle.** Matches folders in `~/Library/Application Support/CrossOver/Bottles/` that contain `cxbottle.conf`. The path set is the bottle folder, plus launcher apps in `~/Applications/CrossOver/<bottle name>/` if they exist. CrossOver itself and its preferences are not part of a bottle's path set. Post-restore: if CrossOver is running, ask the user to quit and reopen it so it picks up the bottle.

**Steam game** (`steam.json`). Matches folders in `steamapps/common` of each Steam library that `libraryfolders.vdf` lists, external drives included. The game's `appmanifest_<appid>.acf` (found by its `installdir`) gives its name, app ID and when it was last played; the folder's own app gives the bundle ID and icon, which the generic scanner uses to find saves in `~/Library`. The path set is the game folder, its manifest, and its Workshop items and their manifest, so Steam sees it as installed after a restore. A folder without a manifest, left behind by an uninstalled game, is archived on its own. Steam's own folders (`Steamworks Shared`, `Steam Controller Configs`) aren't games. Saves Steam Cloud keeps aren't archived. Checked on the development Mac on 2026-12-10 with Factorio, NEEDY GIRL OVERDOSE and leftover folders.

**Steam** (`Families/steam.json`). Steam itself leaves `~/Library/Application Support/Steam`, which holds every game, and lists its own parts there by name: the client, settings, `userdata` and caches. Without this the games would show as shared with Steam and could never be deleted.

**Install folders.** Not a family rule, since it's generic: an app alone in its own folder in `Applications`, named like the app ignoring a trailing year, has that folder as its root. Adobe installs `Presets`, `Scripts`, `Plug-Ins` and `Resources` next to the app, 670 MB for InDesign. Companion apps in the folder whose names start with the app's name go with it and aren't listed as items: After Effects' Render Engine. A folder of unrelated apps, such as `Adobe Acrobat DC` with Acrobat and Distiller, isn't taken.

**Adobe** (`adobe.json`). Checked with InDesign, Photoshop, Illustrator, After Effects, Lightroom Classic, Acrobat and Distiller, and UXP Developer Tools. The apps weren't installed from `.pkg` files, so there are no receipts, and folder names follow each app's own scheme: `Adobe InDesign/Version 21.0` (major version), `Adobe Photoshop 2026 Settings` (year), `Adobe Illustrator 30 Settings` and `AIRobin 30.2.1` (major version, full version), `After Effects/26.3`. Per-app rules list these in `~/Library/Preferences`, `~/Library/Application Support/Adobe`, `~/Library/Caches` and `/Library/Application Support/Adobe`. Folders every Adobe app uses are left: Camera Raw, CEP, Color, Common, licensing (`SLStore`, `Keyfiles`, `caps`), UXP, Plug-Ins, the Creative Cloud parts, and the `JQ525L2MZD.com.adobe.*` group containers. The archive doesn't include them, and a warning says so. Lightroom Classic catalogues in `~/Pictures/Lightroom` are documents: a warning says where they are, and the user can add the folder. InDesign was archived and restored under a trial root with the helper; every entry matched.

**Microsoft Office** (`microsoft-office.json`). Checked with Excel and PowerPoint. The `UBF8T346G9.Office`, `.ms` and `.OfficeOsfWebHost` group containers, `com.microsoft.office.plist` and the licensing folder `/Library/Application Support/Microsoft/Office365` are shared by the Office apps. Each app's widget group container belongs to that app alone. Office claims the `UBF8T346G9.Office*`, `.ms` and `.OneDrive*` folders, so other Microsoft apps with the same team ID don't. Microsoft AutoUpdate (`MAU2.0`) is left, since every Microsoft app uses it.

**DaVinci Resolve** (`davinci-resolve.json`). The installed copy is the App Store version (`com.blackmagic-design.DaVinciResolveLite`), which keeps everything, the project database included, in its container. For the other versions the family lists `~/Library/Preferences/Blackmagic Design/DaVinci Resolve`, and `~/Library/Application Support/Blackmagic Design/DaVinci Resolve` as a guess because it may hold the project database. Neither path was seen on disk: they're where the downloaded versions are expected to keep these files, and need checking against such an install. `/Library/Application Support/Blackmagic Design`, with shared parts and drivers, is left.

**BlueStacks** (`bluestacks.json`). BlueStacks Air keeps Android's disk images (`Root.qcow2`, `data.qcow2`) in `/Users/Shared/Library/Application Support/BlueStacks`, taken from the paths in its program; the copy on the development Mac had no instance yet, so the folder wasn't there. The multi-instance manager shares it. `/Users/Shared/.bluestacks_ai` and the BlueStacks X launcher folders are guesses. The app's launch daemon and `/Library/Application Support/BlueStacks` come from the generic scanner. A warning says macOS may ask again to allow the helper or virtualisation after a restore.

**Changed signatures.** Files a restore writes carry `com.apple.provenance`, which can't be removed, and macOS checks an app with it again before opening it. An app whose files changed after it was signed opens where it was installed but its restored copy is refused as damaged, while an untouched app restored the same way opens. The review screen and `plan` check the signature of app bundles (`SecStaticCodeCheckValidity` with nested code, a few seconds for a big app), warn when it fails, and the review screen starts with Delete off. Unsigned apps aren't flagged, and neither are apps signed ad hoc: a test app signed ad hoc, then changed, archived and restored with `com.apple.provenance` still opened, so the refusal applies to apps a developer signed, as with the patched InDesign.

## Shared paths

Ownership is worked out on each scan, not stored: the scanner finds every installed app's confident matches, and a path that another installed item also matches is shared. Guesses don't count towards ownership. Storing ownership would go stale as soon as the user installs or removes an app outside App Archiver.

- On archive, a shared path is always included in the archive, so the archive works alone.
- On delete, a shared path is deleted only if no other installed item uses it.
- On restore, a shared path that already exists is left alone, and the restore report says so. The installed copy is the one the other item uses now.

## Archive format

An archive is a document package named `<Item name>.apparchive`. Finder shows a package as one file. Inside:

```
SIGNALIS.apparchive/
  Info.json          item name, bundle ID, version, icon, sizes, macOS version, profile, dates, part list
  Icon.png
  manifest.aar       Apple Archive manifest: every entry's metadata and SHA-256, no file data
  data/
    part-0000
    part-0001
    ...
```

`data/` holds one Apple Archive stream cut into parts of fixed size. Joined in order, the parts are a normal `.aar` file that `aa extract` can read without this app. Info.json lists each part's size and SHA-256.

Parts are 1 GB everywhere: under FAT32's 4 GB limit, and small enough for sync services to upload and download one at a time.

### What the archive keeps

The archiver uses Apple's `AppleArchive` framework, the same format as the `aa` command, because it is built into macOS and stores the metadata this app needs. For every entry it stores:

- type, path, and symlink target
- owner and group IDs, mode
- BSD flags such as `uchg` and `hidden`
- creation, modification and status-change times
- extended attributes, including resource forks
- ACLs
- hard-link groups
- APFS clone groups, so clones come back as clones and not as full copies
- sparse file holes

Paths are stored relative to `/`, such as `Applications/Games/SIGNALIS.app/...` and `Users/name/Library/...`, so restore puts each file at the same absolute path.

Compression is LZFSE by default because it is fast on all cores. The user can choose LZMA for a smaller archive that takes much longer to write. Game data is often already compressed, so the gain varies.

### Attributes macOS won't restore

Some attributes can't be set by an ordinary process, such as `com.apple.provenance`, which this Mac's wrappers have. Apple Archive ignores these errors by default. The restorer turns that off, collects every failure, and lists them in the restore report, so the user knows exactly what differs.

## Streaming and disk space

An internal disk can have less free space than the app being archived. So the archiver never builds an archive locally and then copies it to the destination. An archive in a synced folder is the exception: the folder is on the internal disk, so the archive needs local space until the service uploads it and removes the local copy.

### External drive

The archiver writes parts straight to the drive. Nothing is staged on the internal disk.

### Synced folders

A folder that iCloud Drive, Dropbox, Google Drive or another File Provider service syncs is a destination like any other. App Archiver writes the archive in a scratch folder on the same drive (`FileManager`'s item replacement folder: the user's `TemporaryItems` for the startup disk, `.TemporaryItems` on an external one) and moves it into the destination once it's verified, or once verifying fails, so it can be found. The move is a rename. The service then sees one finished package appear, instead of one that changes for minutes while parts are written, verified and Info.json is rewritten, so it hashes the package once and never uploads an unfinished or cancelled archive. iCloud Drive computes SHA-1 and SHA-256 chunk hashes over a whole package before uploading any of it. Without a scratch folder on the same drive, the archive is written in place. The service uploads the archive in its own time. App Archiver doesn't manage or wait for uploads, and has no commands to download an archive or remove its download (an earlier version had Download Now and Remove Download for iCloud Drive; they were removed on 2026-12-10).

The part that needs care is an archive whose local copy the service removed. Every service leaves the same kind of placeholder: the file or folder keeps its name and size and carries the `SF_DATALESS` flag, and the system downloads its data when a program reads it. `lstat` reads the flag without starting a download. Foundation's `ubiquitousItem…` keys don't help here: they say nothing for Dropbox and Google Drive files. `FileManager.evictUbiquitousItem(at:)` removes the local copy for all of them (checked on iCloud Drive and Dropbox on 2026-12-10).

iCloud Drive keeps a package as one item: removing the download makes the `.apparchive` folder itself dataless, and looking up any path inside it, even with `stat`, downloads the whole package and blocks until it's done (on 2026-12-08 a `stat` of `Info.json` in a 1.7 GB archive took 3.4 seconds and brought back all of it). Dropbox and Google Drive keep each file apart, so single parts and `Info.json` can be dataless while the package folder isn't. So:

1. App Archiver checks the package folder first and looks inside only if it isn't dataless.
2. The library never reads a dataless `Info.json`, or one in a dataless package. It lists such an archive from what it read last time and shows a copy of its icon kept in App Archiver's support folder. An archive it has never read is listed once it's on the Mac.
3. Restore and Check (`ArchivePackage.whileDownloaded`) download every dataless item of the archive, one at a time with progress, work on it, and evict those items again, so the archive is left as it was. A restore needs space for the restored files plus what it downloads. A download is started with `startDownloadingUbiquitousItem` and waited for by polling the flag, so a cancel stops it at once. iCloud Drive goes on downloading after a cancel and accepts an eviction meanwhile, then finishes the download anyway, so the eviction waits until `ubiquitousItemIsDownloading` turns false (checked on 2026-12-10 with a 3.4 GB archive).

`FileManager.trashItem` works in iCloud Drive (the item goes to iCloud Drive's Trash) but fails in Dropbox folders, which have no Trash on this Mac. App Archiver then says so and leaves the archive, rather than deleting it.

## Verification

The archiver never deletes originals before verifying. While writing, it stores a SHA-256 of each file's data next to that entry in the archive, computed from the source as it reads it. Verification then proves the stored archive decodes back to exactly what was read:

1. Each part is read back from the destination and its SHA-256 compared with the hash computed while writing it.
2. The verifier decodes the read-back stream, hashes every entry's data again and compares it with the stored hash. It writes `manifest.aar` from the decoded entries as it goes.
3. Apple Archive stores a file whose data matches an earlier file's as a reference to that file (`SLC`). The verifier checks that each reference's SHA-256 matches the data it points to.
4. A metadata scan of the originals is compared with the decoded entries, to catch files that changed or appeared while archiving. It compares type, size, owner, group, mode, flags, modification time, extended attributes, ACLs and hard links, but doesn't read the data again.

The archiver verifies after the whole archive is written, in a synced folder too, while the archive is still on the Mac. A later Check of an archive whose local copy a sync service removed downloads what's missing and removes the downloads again afterwards.

## Post-restore steps

Named steps that profiles or the generic scanner turn on:

- `preferences`: macOS caches preferences in `cfprefsd`, so a restored plist can be overwritten by the cached version. After restoring anything in `~/Library/Preferences`, the restorer restarts the user's `cfprefsd`.
- `launchd`: deleting an app's originals first unloads its launch agents with `launchctl bootout`. A restore loads again, with `launchctl bootstrap`, the agents that were loaded when the archive was made. macOS may ask the user to approve background items again. Launch daemons are unloaded and loaded the same way in the system domain, by the helper.
- `launchServices`: register restored apps with LaunchServices so Finder, Spotlight and "Open With" see them.
- `crossover`: ask the user to reopen CrossOver.
- `steam`: if Steam is running, ask the user to reopen it so it sees the restored game.

## Architecture

- Swift and SwiftUI, macOS app distributed outside the Mac App Store. It can't be sandboxed: it reads other apps' data, needs Full Disk Access, and needs App Management permission to change and delete other apps' bundles.
- A privileged helper registered with `SMAppService.daemon` does what needs root. It's the core library running as root behind a small XPC interface, and it's only used for paths that need it, so the app keeps doing everything else with its own Full Disk Access. See Helper below.
- The core logic lives in a Swift package with a command-line tool, so archive, verify and restore can be tested from Terminal before any UI exists.

Components:

- Scanner: generic scanner and profile engine.
- Library and journal: JSON files in `~/Library/Application Support/App Archiver/`. The library lists archive folders and caches each archive's Info.json. Each archive's Info.json is the record of what it holds.
- Archiver: Apple Archive stream, part splitter, hashing.
- Destinations: any folder. Synced folders need nothing special beyond handling dataless placeholders.
- Verifier.
- Restorer: staging, conflict rules, post-restore steps.
- Helper: privileged file operations over XPC.

## Helper

The helper is `Contents/MacOS/AppArchiverHelper` inside the app, registered with `SMAppService.daemon` from `Contents/Library/LaunchDaemons/com.martinrusetski.apparchiver.helper.plist`. macOS asks the user to allow it under Login Items & Extensions. launchd starts it on demand, and it quits after a minute without connections.

What it does, and when the app asks it:

- Write the archive stream. When some files only root can read, the helper reads all roots in one pass and sends the uncompressed Apple Archive stream through a pipe. The app compresses it, cuts it into parts and hashes them as usual. One pass matters for the same reason as in the app: same-data clusters are numbered per pass.
- Scan files for verification, the same way, with metadata keys only.
- Unpack a restore into the staging folder, so files get their owners back. Folders the restore creates above the archived roots go to the user, so the app can move its own roots out of staging.
- Remove extended attributes clones inherited, in staging.
- Move a root from staging into place, move a root aside for deleting, move it back, move it into the calling user's Trash, delete a staging folder.
- `launchctl bootout` and `bootstrap` in the system domain, for launch daemons.

The planner decides which roots need admin rights: a root whose folder the user can't change, with files owned by another user, with a system lock flag, or with files only root can read. Those roots are recorded in Info.json (`adminRoots`) and the journal, so a restore, a later check and recovery route the same roots through the helper. Roots macOS protects with System Integrity Protection are never deleted.

Checks, because it runs as root:

- It accepts connections only from code signed by its own developer team with the identifier of the app or the command-line tool. An ad hoc signed build can't use it.
- It never changes `/`, top-level folders, direct children of `/Library`, `~`, `~/Library` and its direct children, `/System`, `/usr` outside `/usr/local`, `/private` outside temporary folders, and the like.
- It moves to the Trash only paths moved aside for deleting (`.apparchiver-deleting-*`), and only into the calling user's own Trash on that volume. It deletes only staging folders (`.apparchiver-staging-*`) that belong to the calling user, unpacks only into such staging folders, and moves files into place only from them, onto paths that don't exist.
- It runs launchctl only to boot out a label or bootstrap a plist in `/Library/LaunchDaemons`.

The helper is subject to macOS privacy protection like any process. If a plan has both files only root can read and data somewhere macOS protects (`ProtectedData`), the helper reads both and needs Full Disk Access of its own. macOS doesn't let a program grant that, so the helper reports whether it has it (it can open the system's TCC database only with it), the review sheet blocks such an archive until it does, with a button that opens the settings and shows the helper in Finder, and the archiver checks again before it starts.

## Updates and releases

Sparkle updates the app from `appcast.xml` on main. Info.plist holds the feed's address and the public half of the EdDSA key that signs each update. Sparkle asks on the second launch whether to check automatically, and Settings has the switch. The build number is the count of commits on main, so each release's is higher than the last.

Releases are signed with the Apple Development certificate, not ad hoc. macOS keeps Full Disk Access for the app and the helper only while the signature's team and identifiers stay the same, and the helper only accepts the team's code, so an ad hoc build would lose both on every update. The app isn't notarized, so the first launch of a downloaded copy needs Open Anyway, or the quarantine attribute removed. Sparkle doesn't add one to the updates it installs.

An update replaces the helper's binary inside the app. The running helper quits after a minute without connections, and launchd starts the new one at the next connection. Until then a helper with a different `HelperInfo.version` doesn't count as running.

`scripts/release.sh` sets `VERSION`, commits, and pushes a tag `vX.Y.Z` with the release notes, which starts `.github/workflows/release.yml`. It tests, builds and checks the DMG, then publishes in an order that never points anyone at a missing file: the GitHub release with the DMG, then the appcast entry with the tag's notes, then the cask in `martinrusetski/homebrew-tap`. A retry reuses a DMG already published, since its signature is in the appcast. The cask removes the quarantine attribute, puts `apparchiver` on the PATH, unloads the helper on uninstall, and its zap leaves archives alone.

## Safety rules

- Never delete anything before verification passes.
- Never delete a shared path another installed item uses.
- Delete all or nothing: before deleting, every root is renamed aside in its own folder. If macOS refuses one rename, the others are renamed back and nothing is deleted. Before an archive starts, roots that can't be deleted without admin rights (root-owned, system-locked, or in a folder the user can't write) are reported, and the archive doesn't start if it was asked to delete originals.
- Never archive or restore an item while it runs.
- Cancelling is checked between reads and writes. A cancelled archive deletes its partial package; a cancelled restore deletes its staging folder. Once originals start moving to the Trash, or restored files into place, the operation can't be cancelled, and the app says so.
- The app and the CLI hold a power assertion (`beginActivity` with `idleSystemSleepDisabled`) while an operation runs, so the Mac doesn't sleep in the middle of one.
- Never follow symlinks while archiving.
- Every operation can run as a dry run that shows what it would do.
- Journal: every operation writes its steps to the journal before doing them. After a crash, a dropped external drive or a quit, the app shows the unfinished operation on launch and offers to resume or roll back. Rolling back an unfinished archive deletes the partial archive, and the scratch folder it was written in. Rolling back an unfinished restore removes what it put into place and leaves the archive alone.
- Nothing the user owns is deleted permanently. Originals and archives go to the Trash; deleting an archive needs its own confirmation. Only App Archiver's own staging folders and unfinished archives are deleted outright.

## Testing

- Round-trip tests on a fixture folder that contains every hard case: xattrs, resource forks, ACLs, `uchg` and `hidden` flags, hard links, APFS clones, sparse files, relative, absolute and broken symlinks, a symlink to `/`, root-owned files, empty files, NFD Unicode names, very long paths. Archive, delete, restore, then compare an `aa manifest` of the result with one taken before. They must match apart from the attributes listed in the restore report.
- The same round trip on a real Wine app (a Sikarugir wrapper) and a real CrossOver bottle, followed by launching the game and loading a save.
- Synced-folder tests with a fake service whose removed files keep their size but read as zeros, pruning either the whole package (like iCloud Drive) or single files (like Dropbox), to check that the library doesn't download anything and that restore and Check download what they need and remove it again. A manual check against a real Dropbox folder.
- A restore to another volume, on a disk image the test mounts, compared like the round trip.
- Cancel tests at each step: writing, verifying, unpacking, checking, and just before deleting.
- Steam tests with a fake Steam library: manifests, `libraryfolders.vdf`, leftover folders, and that Steam.app isn't taken for a game.
- App tests (`AppArchiverAppTests`) for the list's rows, older archives, relative dates, folder labels and operation states. They don't drive the interface: that needs an Xcode project with a UI test target, which this SwiftPM package doesn't have.
- Discovery tests that compare the scanner's path set for each installed Adobe, Office, Resolve and BlueStacks app with a manual list.

## Milestones

1. **Core and CLI.** Archive format, Apple Archive streaming, parts, manifest, verify, restore with staging, journal. Sikarugir and CrossOver profiles. External drive only.
2. **App UI.** Item list, review screen, library, progress, restore report.
3. **iCloud Drive.** iCloud Drive as a destination and reading archives whose local copy macOS removed. Later widened to any synced folder.
4. **Native apps, user level.** Generic scanner, ownership of shared paths, review screen with categories, post-restore steps for preferences, launch agents and LaunchServices.
5. **System level.** Privileged helper, `/Library` paths, root-owned files, launch daemons, installer receipts.
6. **Big-app profiles.** Adobe, Office, Resolve, BlueStacks, each checked against a real install.

## Open questions

- App name, icon, and visual style.
- Lowest macOS version to support.
- Optional encryption with `aea` for archives in iCloud Drive. iCloud Drive files are only end-to-end encrypted when Advanced Data Protection is on.
- Whether to add install-time tracking: watch the file system while an installer runs and record what it writes. It would give exact path sets for apps without receipts, such as Adobe apps, but it only helps for apps installed after App Archiver.
