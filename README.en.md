# Android File Transfer for Mac

[简体中文](README.md)

Android File Transfer for Mac is a native macOS app for managing files on Android devices over USB. It is built for Apple silicon as general Rosetta support ends with macOS 28. [Apple Support](https://support.apple.com/en-us/102527)

The app pairs a modern interface with familiar Finder workflows. You can also access an Android device’s shared storage directly in Finder through File Provider. The app supports Quick Look, video streaming, and moving files between folders on the device.

ADB is installed separately. Install it with Homebrew before using the app. This early release may contain bugs. Please [report any you find](https://github.com/chuiink/AndroidFileTransferForMac/issues).

The DMG has yet to be verified. If it fails to open, you can download the source code and build the app yourself.

This is a vibe-coded project, and the English interface is machine-translated. You can fork the project to add features, suggest improvements, or give it a star if you find it useful.

## App Preview

![The main app window browsing a device’s internal shared storage](docs/images/app-preview.png)

## Features

- **Browse and bookmark folders** — Browse Android’s internal shared storage (`/sdcard`), search the current folder by name, and sort by name, date added, size, or kind. Folder favorites are saved locally for each device and can be opened from the sidebar.
- **Transfer files** — Upload regular files by dragging them in, pasting with `⌘V`, or using the file picker. Download multiple files or folders at once. When an upload encounters a name conflict, replace the existing file, skip the upload, rename it, or keep both.
- **Manage files** — Create folders, rename or delete items, and move regular files between folders on the same device.
- **Preview files** — Press Space on a selected file. Videos stream on demand over ADB, and other files open in the system Quick Look panel.
- **Work in Finder** — Browse the device, copy files and folders in either direction, edit and save files, and move items to the Trash.
- **See device status** — The sidebar updates as devices connect and disconnect while the browser window is open.
- **Use English or Simplified Chinese** — The interface follows the app’s language setting in macOS. The English app name is **Android file finder**.

## Platform and System Requirements

| Item | Requirement |
| --- | --- |
| Mac hardware | Apple silicon (`arm64`) |
| macOS | 27.0 or later |
| Android device | USB debugging enabled and authorized, with shared storage accessible via ADB. The project specifies no minimum Android version. |
| Mac tools | Android SDK Platform-Tools (`adb`). Running from source requires Xcode with the macOS 27 SDK. |
| Project version | 0.1.0 |

## Getting Started

1. Install Android SDK Platform-Tools on your Mac. The app looks for `adb` at `/opt/homebrew/bin/adb` first, then at `~/Library/Android/sdk/platform-tools/adb` and `/usr/local/bin/adb`.
2. Open `AndroidFiles.xcodeproj` in Xcode, select **Android Files** and **My Mac**, and use the same signing team for the main app and its File Provider extension. Enable developer options and USB debugging on Android, connect the device by USB, unlock it, and approve the debugging request.
3. Select the device in the sidebar. Double-click a folder to enter it, or click a column header to sort by name, date added, size, or kind. Use `⌘F` to filter the current folder by name and `⌘R` to refresh it.
4. Upload files by dragging them into the list, choosing them from the toolbar, or copying them in Finder and pressing `⌘V` in the app. To bookmark a device folder, choose **Add to Favorites** from its context menu. Favorites appear below the devices in the sidebar.
5. To download one or more files or folders, use **Download** in the toolbar or **Download…** in the context menu and choose a destination on your Mac. Folders download recursively, and name conflicts are resolved by adding a number to the new copy.
6. To delete items from the device, choose **Delete** from the context menu or press `⌘Delete`. This permanently deletes the selected items, including the contents of any selected folders.
7. With the main app active, press Space on a regular file to preview it. Use the up and down arrow keys to switch files and Space, Escape, or the close button to exit. Videos open in a custom AVPlayer window and stream directly over ADB using range reads. Seeking reads data from the requested position, and the app imposes no video size limit. Other files download before opening in Quick Look. Preview shortcuts apply while the main app is active.

Video previews use a disk cache of up to 256 MiB per preview, in 4 MiB blocks. The cache prioritizes recently used blocks. Switching files or closing the preview cancels reads and removes its cache from `AndroidFilesVideoPreview/<UUID>/` in the system temporary directory. Playback depends on the formats and codecs AVPlayer supports. If playback fails, the preview window shows an error. You can download the file and open it in another player. This streaming path applies to the main app. Finder uses its own preview workflow.

## Main App Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌘O` | Open a single selected file or enter the selected folder. |
| `⌘U` | Choose Mac files to upload to the current folder. |
| `⌘V` | Upload regular files copied from Finder or another app to the current folder. |
| `⌘C` | Set the selected regular files in the device’s file list as the items to move. |
| `⌘⌥V` | Move the queued files to the current folder. The source and destination must be on the same device and storage volume. |
| `⌘Delete` | Permanently delete the selected device files or folders, including folder contents. |
| `⌘F` | Search the current folder by name. |
| `⌘R` | Refresh the current folder. |
| `⌘[` / `⌘]` | Go back or forward through folder history. |
| `Return` | Start renaming a single selected file or folder, or confirm the name while editing. |
| Space | Preview the selected regular file or close the current preview. |
| `↑` / `↓` | Switch to the previous or next file in the list while previewing. |
| `Esc` | Close the preview, cancel an inline rename, or skip a name conflict. |

In a name conflict dialog, `Return` chooses **Keep Both** by default. After entering a valid new name, press `Return` to continue with that name.

## Device Connection

Open the app manually. The sidebar updates when a device connects or disconnects, or when USB debugging is authorized. The main app stops checking for devices when the browser window closes.

If an older version is still set to open at login, remove it under **System Settings → General → Login Items & Extensions**. [Apple Support](https://support.apple.com/en-mt/guide/mac-help/mh15189/27/mac/27)

If a device disconnects during a transfer, the destination folder may contain a temporary directory whose name begins with `.androidfiles-`.

## Moving Files and Using Finder

- In the main app, select files and press `⌘C` or choose **Move To** from the context menu to replace the list of files to move. Open another folder on the same device and press `⌘⌥V` or click **Move** in the toolbar.
- When you download from the main app, files are staged in the chosen destination folder and moved to their final names once the download completes.
- With an authorized device connected, Control-click it in the sidebar and choose **Open in Finder**. Finder downloads files on demand through the local ADB server. It supports opening and previewing files, editing and saving, creating folders, copying files and folders in either direction, duplicating items, replacing name conflicts, renaming, moving, compressing, and creating Mac aliases.
- Moving items to the Trash in Finder stores them in the device’s `.androidfiles-trash` directory. Use **Put Back** or Undo to restore them while the device is online. Deleting immediately or emptying those items from the Trash permanently removes them from the device.
- Finder supports ordinary hidden files, tags, dates, and display attributes. Tags, creation dates, and Mac extended attributes are saved in the shared app container on this Mac. Modification dates are written back to the device. Open folders update as device files change, and uploads move into place after the transfer completes.
- Finder operations follow Android shared-storage permissions. The extension manages directories whose names begin with `.androidfiles-`. Full synchronization of symbolic links and Mac document packages is unavailable, as are sharing links and collaborative permissions.
- Sign the main app and File Provider extension with the same Apple Development Team. The shared container ID includes that team’s identifier. If the extension is disabled, enable it under **System Settings → General → Login Items & Extensions → File Providers**. After a device disconnects, Finder can retain files that macOS has already cached. Accessing uncached files requires reconnecting the device.
