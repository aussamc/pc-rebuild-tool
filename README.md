# pc-rebuild-tool

Reinstall programs on a freshly wiped Windows PC. Tick apps in a list and every one ends up in one
of three places:

- **Installed**: silently, with winget.
- **Downloaded**: the latest installer is saved to `Downloads\PC-Rebuild-Installers\<app>\` (zips
  are unpacked) for apps with no silent install, such as licensed or niche software.
- **On the links page**: apps that need a browser or a sign-in are listed on a page that opens in your
  browser, with a direct link for each.

Runs on a stock Windows 11 install. Nothing needs to be installed first.

## On a fresh machine

1. In Edge, sign in to github.com and open this repo's **Releases**.
2. Download **Reinstall-vX.Y.Z.exe** from the latest release (the version is in the file name).
3. Double-click it. SmartScreen will say *Windows protected your PC* — the exe isn't code-signed.
   Click **More info → Run anyway**.
4. Accept the UAC prompt (one prompt for the whole run, not one per app).
5. Choose a mode:

   | | Mode | What happens |
   |---|---|---|
   | 1 | Install now | winget apps install silently; a failed install goes on the links page |
   | 2 | Download only | winget installers are downloaded too; nothing is installed |
   | 3 | Both | installs, and downloads the installer for any install that fails |

   Apps marked **Download** in the picker are downloaded in every mode.

6. In the picker, click each app you want to tick it (click again to untick). The **Action** column
   says what will happen: Install, Download, or Link only. Use **Search**, the **Show** filter
   (everything / apps from the old PC / suggested extras / ticked so far) and **Tick all shown** to
   move quickly, then press **Continue**. Ticks are kept while you search and filter; the footer
   counts every ticked app, including ones currently filtered out of view.

As soon as you press Continue, `Sign-in-and-download.html` opens in your browser if any ticked app
needs you. It stays open while installs and downloads run, and has a tick box per app that
remembers your progress. If something fails part-way through, it is added to the page and the page
reopens. At the end you get a summary, a CSV log, and an offer to open the downloads folder.

### Progress

While the list is processed, the top of the window shows two progress bars, each with an estimated
time remaining:

```
PC Rebuild v0.4.1 - 23 app(s)
   App 7 of 23   |   6 finished   |   about 14 min left for everything
   ███████████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░  22%
  Installing Visual Studio Code
     Downloading the installer (110.2 MB)   |   about 25 sec left
     ████████████████████░░░░░░░░░░░░░░░░░░░░░░░░░░░░░░  40%
```

How the estimates work:

- **Downloads the tool does itself** show real bytes and speed.
- **winget installs:** winget doesn't report progress when its output is captured. The tool reads the
  installer's size from the server and estimates the download from your measured connection speed,
  then estimates the install from the installer's size.
- **The whole list:** the current app's time left, plus an average for each kind of app still queued.
- Every estimate starts from a sensible default and is recalibrated as apps finish, so the figures
  get more accurate as the run goes on. Bars are drawn with █ and never move backwards. An app that runs over its
  estimate says so rather than showing a negative time.

> The repo is private, so a `irm … | iex` one-liner can't fetch it anonymously. Downloading the
> release in a signed-in browser is the intended path, and the exe carries everything it needs.

### Before wiping: stage installers to a USB drive

```powershell
.\Reinstall-vX.Y.Z.exe -Mode 2 -StagingRoot E:\Installers
```

The default staging folder is `%USERPROFILE%\Downloads\PC-Rebuild-Installers` — deliberately **not**
OneDrive, so gigabytes of installers never get synced.

> **Network first.** This PC connects through a USB Ethernet adapter (ASIX AX88179 family), not the
> motherboard's Intel port. A fresh Windows install may not have that adapter's driver, which means
> no internet and no way to run this tool. Before wiping, put the ASIX driver on the USB drive (tick
> *ASIX USB Gigabit Ethernet driver* and open its link), or plug the network cable into the
> motherboard's own port for the rebuild.

## Options

| Parameter | Purpose |
|---|---|
| `-Mode 1\|2\|3` | Skip the mode prompt |
| `-StagingRoot <path>` | Where downloaded installers, logs and the links page go |
| `-Select 'A','B'` | Process these catalog names without opening the picker |
| `-IncludeRuntimes` | Start with VC++/.NET/DirectX rows shown (hidden by default — they arrive as dependencies; also a checkbox in the picker) |
| `-ValidateCatalog` | Check every winget/Store ID, find each app's current download, and test every link; installs and downloads nothing |
| `-NoOpen` | Don't open the links page or the downloads folder automatically |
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
| `Id` | winget package ID (`winget`), Store product ID (`store`), or `owner/repo` (`github`) |
| `Url` | Installer URL (`url`), page to read (`scrape`), or the command (`cmd`) |
| `Notes` | Shown in the picker and on the links page |
| `Pattern` | Regex for the installer: asset file name (`github`) or link on the page (`scrape`) |
| `Page` | Where a person gets the app by hand: the link for `page` rows, and the fallback link if anything else fails |

| Method | Install (1) | Download only (2) | Both (3) |
|---|---|---|---|
| `winget` | `winget install --silent` | `winget download` | install; download if the install fails |
| `store` | `winget install -s msstore` | links page | install |
| `url` | download the file at `Url` | same | same |
| `github` | download the newest non-prerelease asset matching `Pattern` | same | same |
| `scrape` | read `Url`, download the first link matching `Pattern` | same | same |
| `cmd` | run the command in `Url` | links page | run |
| `page` | links page | same | same |

`github` and `scrape` find the installer at run time, so the catalog never pins a version that goes
stale. Downloads are never run automatically.

Find a winget ID with `winget search <name>`.

**Edit without rebuilding:** put a `catalog.csv` in the same folder as `Reinstall-vX.Y.Z.exe` — it
overrides the bundled copy.

Run `Reinstall-vX.Y.Z.exe -ValidateCatalog` before a rebuild. winget IDs get renamed and vendor sites get
redesigned over time, and this catches it while you still have a working machine.

## Building

```powershell
.\build\build.ps1 -Version v1.2.0
```

Uses the `csc.exe` bundled with Windows (`%WINDIR%\Microsoft.NET\Framework64\v4.0.30319`), so no SDK
is needed. The build checks that `Reinstall.ps1` parses and the catalog has no duplicate names, then
writes `dist\Reinstall-vX.Y.Z.exe` and its SHA256. The version passed to `-Version` goes into the file name, the file properties and the window title.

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
- **Valhalla, Gigabyte and FileZilla** block automated downloads, and **MusicBee** is only on MEGA,
  so those stay on the links page. `-ValidateCatalog` reports the blocked sites as "??" rather than
  dead.
- **Big downloads:** Acrobat Pro is about 1.7 GB, ONYX about 1 GB, SketchUp about 420 MB.
- **App data isn't restored** — SSH keys, PuTTY/WinSCP sessions, REAPER and ProPresenter libraries,
  licence files. Back those up separately.
