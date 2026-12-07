# Cover Art Fixer for Lyrion Music Server

A plugin for **Lyrion Music Server** (LMS 8.0+ / 9.x) that audits your local music library for albums with **missing**, **small**, or **corrupted** album art, lets you search **MusicBrainz** and the **Cover Art Archive** for high-resolution replacements, and saves your chosen cover directly against the album.

## Features

- **Library Artwork Audit**: Scans your local library asynchronously in small non-blocking batches so playback is never interrupted.
- **Detects All Three Cover Issues**:
  - **Missing**: Albums with no standalone cover file and no embedded track artwork (or a broken database file path).
  - **Small**: Albums whose cover width or height is below your configured minimum (default `500 px`, adjustable on the fly or in Settings).
  - **Corrupted**: Detects zero-byte files, HTML/text error files saved with `.jpg` extensions, truncated JPEG/PNG/GIF/WebP/BMP files, invalid headers, unreadable embedded artwork, and (via LMS's `Image::Scale`) broken compressed scanlines.
- **MusicBrainz & Cover Art Archive Integration**:
  - Uses existing `musicbrainz_id` metadata when available, or searches MusicBrainz by Artist + Album (with automatic relaxed fallback for remastered/deluxe titles).
  - Lets you edit Artist, Album, or paste a MusicBrainz Release / Release-Group UUID or URL directly inside the picker modal.
  - Previews candidate covers with release year, country, format (CD/Vinyl/Digital), cover type, and resolution choices (`Full`, `1200 px`, `500 px`).
  - Obeys MusicBrainz's 1 request/second rate limit and User-Agent policy.
- **Album Context Menu Integration**: Adds **Find / Replace Cover Art** directly under every local album's context (`...` / More) menu in Material Skin, Default Skin, Classic Skin, and mobile/hardware controllers — letting you pick a MusicBrainz cover right in the menu or jump straight to that album in the Cover Art Fixer web UI.
- **Read-Only Library Storage Mode**: Works even if your music folders are mounted read-only! In **Auto** mode (default), covers are saved into the album folder when writable and automatically stored in LMS's own writable plugin directory when read-only — and are automatically re-applied after any LMS library rescan (even a full Clear & Rescan).
- **Safe Save & Instant LMS Refresh**:
  - Validates downloaded image integrity before touching disk.
  - Writes atomically to the album folder (optionally backing up any existing cover file to `.bak`, and supporting multi-disc album folders) or to LMS plugin storage.
  - Immediately updates LMS's SQLite database (`albums.artwork`, `tracks.cover`, `tracks.coverid`) and clears stale `ArtworkCache` entries so the new cover appears right away without needing a full library rescan.

## Installation

### Option 1: Lyrion Music Server Plugin Repository (Recommended)

1. Open the Lyrion Music Server web interface and go to **Settings > Manage Plugins**.
2. Scroll down to **Additional Repositories** and add:
   ```text
   https://raw.githubusercontent.com/mattkoopmans/lms-coverartfixer/main/repo.xml
   ```
3. Click **Apply**.
4. Find **Cover Art Fixer** under third-party plugins, check the box, click **Apply**, and restart Lyrion Music Server when prompted.

### Option 2: Manual Installation

1. Download the latest `CoverArtFixer-<version>.zip` from [Releases](https://github.com/mattkoopmans/lms-coverartfixer/releases) and extract the `CoverArtFixer/` folder into your LMS `Plugins/` directory:
   - **Linux**: `/var/lib/squeezeboxserver/Plugins/CoverArtFixer/` (or `/var/lib/lyrionmusicserver/Plugins/CoverArtFixer/`)
   - **macOS**: `~/Library/Application Support/Squeezebox/Plugins/CoverArtFixer/`
   - **Windows**: `C:\ProgramData\Squeezebox\Plugins\CoverArtFixer\`
   - **Docker**: `<config-volume>/Plugins/CoverArtFixer/`
2. Restart Lyrion Music Server and enable **Cover Art Fixer** in **Settings > Manage Plugins**.

> **Note on permissions**: By default (**Auto** storage mode), Cover Art Fixer writes `cover.jpg` into your album folders when the LMS user (e.g. `squeezeboxserver`) has write permission, and automatically falls back to LMS's own writable plugin directory when your music library is read-only. You can also choose **Album folder only** or **LMS plugin storage only** in Settings.

## Usage

### From any album's context menu
1. Open the context (`...` / **More**) menu on any local album in Material Skin, Default Skin, or a controller app.
2. Select **Find / Replace Cover Art**.
3. Pick a replacement cover directly from the MusicBrainz results, or click **Open in Cover Art Fixer** to customize the search and preview full-resolution images.

### Full library audit Web UI
1. Open **Cover Art Fixer** from:
   - **Extras > Cover Art Fixer** (Default / Classic Web UI), or
   - **Settings > Advanced > Cover Art Fixer > Open Cover Art Fixer** (Default / Classic / Material Skin), or
   - Directly at `http://<your-lms-host>:9000/plugins/CoverArtFixer/index.html`
2. Click **Scan Library** (it also starts automatically on first visit).
3. Filter by **All Issues**, **Missing**, **Small**, **Corrupted**, **OK**, or **All Albums**, and search or sort as needed.
4. Click any album card to open the **MusicBrainz Cover Picker**, review candidate covers, and click **Select & Save**.

## Configuration

Available in **Settings > Advanced > Cover Art Fixer**:

| Setting | Default | Description |
| --- | --- | --- |
| Cover storage mode | `Auto` | `Auto` writes to the album folder when writable and falls back to LMS plugin storage when read-only; `Album folder only` requires writable music folders; `LMS plugin storage only` never touches your music folders and re-applies covers automatically after rescans. |
| Minimum cover dimension (px) | `500` | Flags albums whose cover width or height is below this threshold as **Small**. |
| Saved cover filename | `cover` | Base filename saved in the album folder; extension (`.jpg`, `.png`, etc.) is matched to the downloaded image. |
| Preferred download resolution | `Full` | Download full original resolution, `1200 px`, or `500 px` from Cover Art Archive (can also be overridden per album in the modal). |
| Back up existing cover files | Enabled | Renames existing cover files to `.bak` before saving the replacement. |
| Save to all album folders (multi-disc) | Enabled | Saves the chosen cover into every directory belonging to a multi-disc album. |

## Development & Releases

Run the unit test suite locally:

```bash
prove -v t/coverartfixer.t
```

To publish a new version via the GitHub Actions **Release** workflow:

1. Bump `<version>` in `install.xml` (and `PLUGIN_VERSION` / `USER_AGENT` in `Plugin.pm` / `MusicBrainz.pm`).
2. Commit and push to `main`.
3. Create and push a matching `v`-prefixed tag (for example `git tag v0.2 && git push origin v0.2`).

The Actions workflow builds `CoverArtFixer-<version>.zip`, creates the GitHub Release, copies the zip into `releases/`, verifies its SHA-1 and headers, and updates `repo.xml` automatically.

## License

This project is licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE) for details.
