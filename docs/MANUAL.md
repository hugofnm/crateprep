# CratePrep instruction manual

- [Quick start](#quick-start)
- [Playlists](#playlists)
- [Matching and filing](#matching-and-filing)
- [Blacklist and shared tracks](#blacklist-and-shared-tracks)
- [Master playlists](#master-playlists)
- [Soulseek](#soulseek)
- [USB drive](#usb-drive)
- [Backups](#backups)
- [rekordbox playlists](#rekordbox-playlists)
- [Settings](#settings)
- [Troubleshooting](#troubleshooting)

The app follows the language of your Mac. To choose another one, use **System Settings › General › Language & Region › Applications**.

## Quick start

1. **Plug in your USB drive** and open CratePrep. Allow access to the drive and to Downloads when macOS asks.
2. **Paste the link of a public playlist** from Apple Music, Deezer or Spotify, then click **Import**.
3. **Choose the playlist's folder** with **Files into**. Nothing moves until you do.
4. **Get the missing tracks.** Files that arrive in the watched folder (Downloads by default) are recognized, tagged and filed. You can also drag a file onto a row, or [use Soulseek](#soulseek).
5. **Answer the questions** in the **To review** tab: listen to the preview, then click **That's the One** or **No**.
6. **Before leaving**, open **USB drive** in the sidebar, click **Check Everything and Back Up**, then **Eject**.

## Playlists

- **Add a playlist** with the **+** button or ⌘N. For an Apple Music playlist of your own, share it in Music first, then paste the sharing link.
- **Sync** fetches the tracks added since last time; **Sync All** does it for every playlist. Playlists are also synced when the app opens (can be turned off in the settings).
- **Spotify** only shows the first 100 tracks of a playlist publicly. The app warns you when some are missing: split the playlist into lists of 100 tracks and combine them into a [master playlist](#master-playlists).
- **Tabs** filter the tracks: **All**, **Missing**, **To review**, **Filed**, and, when there are any, **Duplicates?** and **Excluded**.
- **Extended versions**, at the top of a playlist, looks for the "extended" version of each track first, then the normal version.
- The space needed for the missing tracks is estimated at the top of each playlist.

## Matching and filing

- Sure matches are filed automatically once the playlist has a folder.
- A different duration, version or artist puts the track in **To review**.
- Files from the watched folder go to the Trash once the copy has been read back (can be turned off in the settings). Files from elsewhere are only copied.
- **Formats**: MP3, FLAC, M4A (AAC and ALAC), AIFF and WAV. A file from the watched folder that is not in one of your preferred formats is converted before being filed, for example from FLAC to AIFF, and limited to the chosen quality. Files from elsewhere are never converted: some players cannot read FLAC.
- A small wave next to the title marks a lossless file.

**Right-click a track** to play a preview, show it in the Finder, search for it by hand, choose its file, replace it with another one or rebuild it. A replaced file goes to the Trash.

**Undo**: ⌥⌘Z in the Edit menu undoes a replacement, a rejection or a blacklisting, as long as the app stays open.

**Drive unplugged**: the playlist goes offline. You can still search, download and review; tracks are filed when the drive returns. Everything else is greyed out.

## Blacklist and shared tracks

- A blacklisted track is no longer downloaded or filed in any playlist, even if it comes from another service. You can also blacklist it in a single playlist. A file already on the drive stays there.
- **Blacklist**, in the sidebar, lists these tracks. **Allow Again** takes one off the list.
- A track shared by several playlists is filed in only one of them (can be turned off in the settings). **File Here Too** makes an exception.

## Master playlists

A master playlist combines several playlists, even from different services, into a single folder. Create one with ⇧⌘N.

- **Sure duplicate** (same ISRC code, or same title, same artist and same duration within 5 seconds): merged into a single file.
- **Doubt** (other duration, extended version, similar title): both tracks are on hold in **Duplicates?** until you choose.
- **Sync** reads every combined playlist again and adds what is new, without forgetting your choices. A track removed from a playlist disappears from the list, but its file stays on the drive.

## Soulseek

CratePrep can look for missing tracks on the Soulseek network with [slskd](https://github.com/slskd/slskd), which it downloads from GitHub when you click **Install**.

### Setting it up

1. Open **Settings › Soulseek** and turn on **Enable Soulseek**.
2. Enter your username and password. [Create an account](https://www.slsknet.org/news/node/1) if you do not have one.
3. Click **Install**, then **Start** if needed. The status becomes **Connected**.

Your Soulseek password is stored unencrypted on your Mac, in CratePrep's data and in the slskd configuration. Do not reuse a password from another service.

### Downloading

- Tick missing tracks, then click **Download Selection**, or click **Find** on a row.
- **Downloads**, in the sidebar, shows progress, speed and a log of what failed.
- **Manual search** (the magnifying glass) shows every file found, with what is wrong with each. The one you choose is filed without further questions.
- If a user refuses or does not respond, the next one is tried. The queue is kept when you quit the app, and tracks not found are searched again every day while the app is open.
- Right-click a download or a result to block its user. **Settings › Downloads** lets you unblock them.
- Files arrive in a cache folder, then are filed and removed from your Mac.

### How files are chosen

- If nobody has the preferred format, an equivalent is downloaded then converted: FLAC, WAV and AIFF between each other, MP3 and AAC between each other. Creating an MP3 requires `lame` or `ffmpeg` (`brew install lame`).
- Lossless downloads are reduced to 16-bit and 48 kHz at most, which every player reads. The settings let you keep 24-bit or the original quality.
- If "artist + title" gives nothing usable, the app searches for the title alone, then the artist alone. A file is then taken only if its duration is within 3 seconds and if the artist or album confirms it.
- If nothing is certain but a file is close, it is downloaded and put in **To review**. A rejected file is not offered again for that track.
- A file whose name announces another version (remix, live, instrumental…) is never taken automatically.
- **Fake lossless**: an MP3 re-recorded as FLAC, AIFF or WAV is recognized by its sharply cut treble. Another user is then tried; if nobody has better, the file goes to **To review**. Answering **No** also blocks its sender (can be turned off in the settings). A 256 kbps AAC cannot be detected.

### Sharing

Many users send nothing to people who share nothing.

- **Buffer folder**: CratePrep shares a folder filled with metronome clicks generated on your Mac. Everything you add to it is public. It can be turned off.
- **Share the playlists of the USB drive** (off by default) makes the playlist folders public as long as the drive is plugged in. A playlist filed at the root of the drive is not shared, because the whole drive would be. Ejecting the drive from CratePrep stops the uploads first.
- **CratePrep › About CratePrep** shows the totals downloaded and uploaded, and the ratio.

Only share what you have the right to distribute.

## USB drive

**USB drive**, in the sidebar, shows each drive that is plugged in.

- **Space**: a bar shows what is used by each playlist, other music, rekordbox, the Trash and the rest.
- **Ready to play?** lists what remains to be settled.
- **Check Everything and Back Up** checks the new files and updates the backup. **Eject** releases the drive.
- **Rename…** does not touch the files: playlists and backups follow.
- **Check Everything** looks for damaged files, missing covers, fake lossless files and long silences at the start or end. A truncated MP3 can go unnoticed.

### Formatting

> [!WARNING]
> **Format…** erases the whole disk, including its other volumes. It cannot be undone.

The drive is prepared as FAT32 with an MBR table, which every player reads. The playlist folders are then recreated, and the backup can be put back on it. You must type the name of the drive to confirm.

## Backups

- Click **Add…** in **USB drive**, then choose a folder on the Mac, a network share or a second drive.
- The whole drive is copied when the app opens, when the drive is plugged in and after each filing. Nothing runs while the app is closed.
- The copy goes in one direction only and never deletes anything: what disappeared from the drive goes to **Removed files**. If many files disappear at once, nothing is set aside without your consent.
- **Restore…** copies a backup to another drive; the playlists then use that drive.

## rekordbox playlists

At the top of a playlist, **Link to a rekordbox playlist…** makes a playlist on the drive follow the folder: files added to the folder enter it, those that disappear leave it. The rekordbox library of your Mac is read from a copy, never modified.

> [!IMPORTANT]
> These formats are not documented by Pioneer DJ. **Try the drive on a player before relying on it.**

### Linking a playlist

1. In rekordbox, create the playlist and export it to the drive, even empty.
2. In CratePrep, choose it with **Link to a rekordbox playlist…**.
3. Close rekordbox: the drive is only updated when rekordbox is closed.

Both libraries of the drive are updated: `export.pdb`, read by most players, and `exportLibrary.db`, read by the most recent ones. Covers are copied too.

### BPM, key, beat grid and waveforms

rekordbox only analyses its own Collection. **Analyse**, under the name of the linked playlist, takes care of it: the app opens rekordbox, has it import the folder, waits for the analysis, closes rekordbox if it was closed, and copies the analysis to the drive.

- macOS asks for the **Accessibility** permission, because rekordbox can only be controlled through its menus. Do not touch the keyboard while rekordbox is in front.
- Automatic analysis must stay enabled in rekordbox.
- **Settings › Files › Have rekordbox analyse new tracks** does it by itself when the Mac is idle.
- By hand: in rekordbox, **File › Import › Import Folder**, wait for the analysis, then close rekordbox.
- A track replaced after its analysis must be reanalysed in rekordbox (**Track › Analyze Track**): importing does not pick it up again.

### Good to know

- Cue points set in the Collection are not copied.
- A track removed in rekordbox is not put back by itself: **Put Back** does it. Tracks you add there stay.
- Exporting the playlist again from the Mac can replace its content on the drive.
- If many files disappear at once, nothing is removed without your consent.
- The last ten versions of the libraries are kept in `~/Library/Application Support/CratePrep/rekordbox copies`. To go back, close rekordbox and copy the files to `PIONEER/rekordbox` on the drive.

## Settings

| Tab | What it contains |
| --- | --- |
| **Files** | Watched folder, Trash, sync on launch, shared tracks, rekordbox analysis, folders where your music already is |
| **Soulseek** | Account, engine status, buffer folder, other shares |
| **Quality** | Preferred formats, minimum bitrate, fake lossless files, conversion |
| **Downloads** | Limits, attempts, blocked users, cache folder |

## Troubleshooting

**The app cannot read the drive or the watched folder.** Allow access in **System Settings › Privacy & Security › Files & Folders**.

**A drive cannot be ejected.** Close the apps that are using it, such as rekordbox, then try again.

**The drive was lost.** In the playlist, click **Lost the drive?** and choose another folder. If you have a backup, restore it to the new drive first: the tracks will be recognized there.

**The rekordbox analysis does not start.** Allow CratePrep in **System Settings › Privacy & Security › Accessibility**, and close any dialog window in rekordbox.

**Soulseek does not connect.** Check your username and password, then look at **Downloads › Log**. The **Files** menu there opens the CratePrep and slskd logs.

**Where is my data?** In `~/Library/Application Support/CratePrep`. Downloads in progress are in `~/Library/Caches/CratePrep`. An installation that started with a French-only version keeps some folder names in French.
