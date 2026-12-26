# CratePrep

A Mac app that prepares a DJ USB drive from Apple Music, Deezer or Spotify playlists and your own audio files.

1. **Import**: paste the link of a public playlist. No account or API key needed.
2. **Sort**: the app finds the tracks already on your Mac or on the drive, and lists the missing ones.
3. **Collect**: it watches a folder (Downloads by default) and matches each new file with the right track. Missing tracks can also be searched on Soulseek.
4. **Tag**: title, artist, album, genre, date, track number and cover, without re-encoding the sound.
5. **File**: the file goes to the playlist's folder on the drive, and optionally into a rekordbox playlist on that drive.

The app is available in English and French, and follows the language of your Mac.

**[Read the instruction manual](docs/MANUAL.md)** to learn how to use it.

## Installation

You need macOS 15 or later, and Xcode.

```bash
./scripts/build.sh
```

The app is created in `build/CratePrep.app`: drag it to Applications. With an "Apple Development" certificate in your keychain, macOS keeps the permission to access the drive from one version to the next.

## Development

```bash
swift test
```

- Tests on real audio files need `ffmpeg`; they are skipped without it.
- `CRATEPREP_LIVE=1 swift test --filter LiveTests` reads real playlists online.
- To try the app without touching its data, set `CRATEPREP_DATA` to an empty folder.

| Folder | Content |
| --- | --- |
| `Sources/CratePrepCore` | Playlist reading, matching, tags, filing, rekordbox libraries |
| `Sources/CratePrep` | SwiftUI interface and sequencing of the steps |
| `Resources` | English and French translations |
| `docs` | Instruction manual |

### Translations

The code is written in English, and the English text is the key of each translation. SwiftUI views localize their text by themselves; elsewhere, wrap it in `L("…")`. Then add the French version to `Resources/Localizable.xcstrings`, which Xcode can edit. `scripts/build.sh` puts the translations in the app; under `swift run`, everything is in English.

### Commits

Commit messages follow [Conventional Commits](https://www.conventionalcommits.org).

## Disclaimer

CratePrep is not affiliated with Apple, Deezer, Spotify, Soulseek, slskd or AlphaTheta / Pioneer DJ. Only download and share what you have the right to. The rekordbox formats are not documented by their publisher: try your drive on a player before relying on it.

## License

[MIT](LICENSE)
