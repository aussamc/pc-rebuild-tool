# pc-rebuild-tool

Reinstall programs on a freshly wiped Windows PC. Pick apps from a list; the tool installs them
silently with **winget** where it can, and downloads installers or writes a manual-download list
where it can't.

Runs on a stock Windows 11 install. Nothing needs to be installed first.

## On a fresh machine

1. In Edge, sign in to github.com and open this repo's **Releases**.
2. Download **Reinstall.exe** from the latest release.
3. Double-click it. SmartScreen will say *Windows protected your PC* — the exe isn't code-signed.
   Click **More info → Run anyway**.
4. Accept the UAC prompt (one prompt for the whole run, not one per app).
5. Choose a mode:

   | | Mode | What happens |
   |---|---|---|
   | 1 | Install now | winget installs silently |
   | 2 | Stage installers only | installers downloaded to a folder, nothing installed |
   | 3 | Both | installs what it can, stages or lists the rest |

6. In the picker, click each app you want to tick it (click again to untick). Use **Search**, the
   **Show** filter (everything / apps from the old PC / suggested extras / ticked so far) and
   **Tick all shown** to move quickly, then press **Continue**. Ticks are kept while you search
   and filter; the footer counts every ticked app, including ones currently filtered out of view.

Afterwards you get a summary, a CSV log, and `ManualDownloads.txt` for anything licence-walled.

> The repo is private, so a `irm … | iex` one-liner can't fetch it anonymously. Downloading the
> release in a signed-in browser is the intended path, and the exe carries everything it needs.

### Before wiping: stage installers to a USB drive

```powershell
.\Reinstall.exe -Mode 2 -StagingRoot E:\Installers
```

The default staging folder is `%USERPROFILE%\Downloads\PC-Rebuild-Installers` — deliberately **not**
OneDrive, so gigabytes of installers never get synced.

## Options

| Parameter | Purpose |
|---|---|
| `-Mode 1\|2\|3` | Skip the mode prompt |
| `-StagingRoot <path>` | Where installers, logs and `ManualDownloads.txt` go |
| `-Select 'A','B'` | Process these catalog names without opening the picker |
| `-IncludeRuntimes` | Start with VC++/.NET/DirectX rows shown (hidden by default — they arrive as dependencies; also a checkbox in the picker) |
| `-ValidateCatalog` | Check every winget ID and link; installs nothing |
| `-CatalogPath <file>` | Use a specific catalog |
| `-NoElevate` | Don't relaunch as Administrator (script use only; the exe always elevates) |
| `-NoPause` | Don't wait for Enter at the end |

## The catalog

`src/catalog.csv` drives everything. Edit it in Excel or a text editor.

| Column | Meaning |
|---|---|
| `Name` | Shown in the picker; must be unique |
| `Category` | Grouping, e.g. `Dev`, `Homelab`, `Audio-AV`. `Runtimes` is hidden by default |
| `Source` | `Installed` = was on the old PC · `Suggested` = extras (Ninite's catalogue) |
| `Method` | See below |
| `Id` | winget package ID (`winget`) or Store product ID (`store`) |
| `Url` | Installer URL (`url`), vendor page (`page`), or the command (`cmd`) |
| `Notes` | Shown in the picker and in `ManualDownloads.txt` |

| Method | Install mode | Stage mode |
|---|---|---|
| `winget` | `winget install --silent` | `winget download` |
| `store` | `winget install -s msstore` | listed as manual |
| `url` | downloaded, never auto-run | downloaded |
| `cmd` | runs the command in `Url` | listed as manual |
| `page` | listed in `ManualDownloads.txt` | same |

Find a winget ID with `winget search <name>`.

**Edit without rebuilding:** put a `catalog.csv` in the same folder as `Reinstall.exe` — it
overrides the bundled copy.

Run `Reinstall.exe -ValidateCatalog` before a rebuild. winget IDs get renamed over time, and this
catches it while you still have a working machine.

## Building

```powershell
.\build\build.ps1 -Version v1.2.0
```

Uses the `csc.exe` bundled with Windows (`%WINDIR%\Microsoft.NET\Framework64\v4.0.30319`), so no SDK
is needed. The build checks that `Reinstall.ps1` parses and the catalog has no duplicate names, then
writes `dist\Reinstall.exe` and its SHA256.

`src/Launcher.cs` is a small C# host: it extracts the embedded `Reinstall.ps1` and `catalog.csv` to a
temp folder, runs them under Windows PowerShell, and cleans up. That compiler only supports C# 5.

## Releasing

```powershell
git tag v1.2.0
git push origin v1.2.0
```

GitHub Actions builds the exe and publishes it with its SHA256 to a Release. Pushes to `main` and
pull requests build too, with the exe available as a workflow artifact.

## Known quirks

- **Spotify** refuses to install from an elevated session. If it fails, install it normally.
- **Docker Desktop, WSL, VALORANT** need a reboot before they work.
- **openclaw** (`cmd` row) needs Node.js. The tool installs winget rows first and refreshes `PATH`,
  so selecting both in one run works.
- **App data isn't restored** — SSH keys, PuTTY/WinSCP sessions, REAPER and ProPresenter libraries,
  licence files. Back those up separately.
