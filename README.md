<h1 align="center">mpv-rich-presence</h1>

<p align="center">
  <b>Discord Rich Presence for mpv</b> that recognizes anime, movies, TV and music,<br>
  tracks your anime on AniList and MyAnimeList, and scrobbles your music to Last.fm.
</p>

<p align="center">
  <a href="https://github.com/Sirye8/mpv-rich-presence/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/Sirye8/mpv-rich-presence?label=release"></a>
  <a href="LICENSE"><img alt="License: AGPL-3.0" src="https://img.shields.io/badge/license-AGPL--3.0-blue"></a>
  <img alt="Windows and Linux" src="https://img.shields.io/badge/platform-Windows%20%7C%20Linux-lightgrey">
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#discord-cards">Discord cards</a> ·
  <a href="#the-panel">The panel</a> ·
  <a href="docs/user-guide.md">User guide</a> ·
  <a href="#build-from-source">Build</a>
</p>

<p align="center">
  <img src="screenshots/panel-overview.png" alt="The panel's home page over a video, and a prompt asking which of five shows called Utopia is playing" width="860">
</p>

## Highlights

- **Knows what you're playing.** Anime is matched on AniList, including seasons, sequels, films, OVAs, recaps and absolute episode numbers. Movies and TV are matched on TMDB, with Wikidata and TVmaze as fallbacks. Music is matched on MusicBrainz, with optional AcoustID fingerprinting. Names with typos or missing spaces are still found, and phone videos are left alone.
- **Asks when it isn't sure.** If two titles fit a file almost equally well, a small prompt shows them with cover, year and rating. Your answer is remembered for the whole series.
- **Cards that look right.** Each card shows cover art, the episode or year, a progress bar and up to two buttons, such as **View on AniList**, **View on TMDB**, **View on Last.fm** or a link to your own profile.
- **Tracks anime on AniList, MyAnimeList or both.** Counts real watch time and updates your list manually, after asking, or automatically. A jump from episode 1 to 5 is sent one episode at a time, so your activity lists every episode.
- **Edits your whole list.** Browse it as rows or covers, record an episode with one click, and change the status, score, dates or notes of any anime. The last change can be undone. Scores use your AniList account's own system, such as 0 to 100 or 5 stars, and are converted for MyAnimeList.
- **Last.fm scrobbling.** Scrobbles with Now Playing updates, an offline queue and **Love**.
- **An in-player panel.** Press **Alt+p** to see and change everything. It has search, quick switches, Undo for every change, and colors taken from the cover of what's playing.
- **Light on resources.** Recognition runs inside the plugin. Python only starts for accounts, list tracking and Last.fm.
- **Updates itself.** mpv tells you when a new version is out and installs it from the panel. Your settings and history stay. You can turn the check off.
- **Private when you want.** Hide a file or folder, filter folders, hide Discord for an hour or start a private session that stops lookups and tracking.

## Install

1. Download `mpv-rich-presence-windows-x64.zip` or `mpv-rich-presence-linux-x64.zip` from the [latest release](https://github.com/Sirye8/mpv-rich-presence/releases/latest). The Linux ZIP uses your system's Python 3.9 or newer.
2. Close mpv. Copy the ZIP's `scripts` and `script-opts` folders into your mpv config directory: `%APPDATA%\mpv` on Windows, `~/.config/mpv` on Linux.
3. Start the Discord desktop app, then open any video or song in mpv. The card appears on your profile.
4. Press **Alt+p** to open the panel.

**Upgrading?** From v3.2 on, the **Updates** page in the panel does it for you. To upgrade by hand, copy only the `scripts` folder and keep your `rich-presence.conf`. Your settings, matches and history in `data.sqlite3` carry over. See [install or upgrade](docs/user-guide.md#install-or-upgrade) for portable installs and older versions.

## Discord cards

What your friends see, with the matched title, artwork and links:

| Anime · AniList | Movie · TMDB |
| :---: | :---: |
| <img src="screenshots/discord-anime.png" alt="Discord card: Watching Kusuriya no Hitorigoto, episode 5/24 by SubsPlease, with a progress bar and a View on AniList button" width="420"> | <img src="screenshots/discord-movie.png" alt="Discord card: Watching Interstellar, 2014, with a progress bar and a View on TMDB button" width="420"> |
| **TV · TMDB** | **Music · Last.fm** |
| <img src="screenshots/discord-tv.png" alt="Discord card: Watching Severance, S01E02, with a View on TMDB button" width="420"> | <img src="screenshots/discord-music.png" alt="Discord card: Listening to Bring Me to Life by Evanescence from Fallen, with a View on Last.fm button" width="420"> |

| Two buttons, one linking your AniList profile | Profile sidebar | Status in the friends list |
| :---: | :---: | :---: |
| <img src="screenshots/discord-profile-buttons.png" alt="Discord card with View on AniList and My AniList buttons" width="420"> | <img src="screenshots/discord-sidebar.png" alt="The same activity in Discord's profile sidebar" width="260"> | <img src="screenshots/discord-status.png" alt="Friends list entry showing the anime title as the status" width="190"> |

Choose the buttons in **Appearance → Buttons**: the matched site, a fixed site such as MyAnimeList or IMDb, a YouTube or Google search, your **AniList**, **MyAnimeList** or **Last.fm** profile, or a custom link.

## The panel

Press **Alt+p** in mpv. The home page has a search box, the current file, tiles for the things you switch most, and the sections below. Use the mouse, or the arrow keys with Enter and Escape. Changes are saved right away, and **Undo** or Ctrl+Z takes them back. Hover over a setting, or stop on it with the keyboard, to see what it does.

You can drag the panel, resize it, zoom it with Ctrl and the wheel, and rearrange the home page.

| Section | What it's for |
| --- | --- |
| **Now playing** | The live card and its preview, your list progress, Last.fm status, **Why this match?** and **Hide Discord for 1 hour**. |
| **Anime lists** | Browse and edit your list, connect AniList, MyAnimeList or both, see watch time, choose a tracking mode and review **Pending updates**. |
| **Last.fm** | Connect, scrobble, love tracks and review queued plays. |
| **Appearance** | Card text, artwork, buttons, timers and presets, with a live preview. |
| **Recognition & folders** | Choose where to look for a file or folder, pin a match, set up the not-sure prompt and personal videos, and change saved choices. |
| **Privacy & windows** | Hide files or folders, set folder filters, start a private session or pick which mpv window shares. |
| **Panel look** | Theme, colors, blur, motion, size and position of the panel, and where prompts appear. |
| **Saved data** | Find and clear saved matches, caches and watch records. Export and import your settings. |
| **Updates** | Your version, a check for a newer one, and its installation. |
| **Diagnostics** | Release, Discord status, provider and service health at a glance. |

<table>
  <tr>
    <td align="center" width="50%"><img src="screenshots/panel-pick.png" alt="The prompt Which one is this? with five shows called Utopia, their covers, years and ratings"><br><sub>The <b>not-sure prompt</b> asks which title it is</sub></td>
    <td align="center" width="50%"><img src="screenshots/panel-why.png" alt="Why this match, with the titles that were compared and how far they were behind"><br><sub><b>Why this match?</b> shows what was compared</sub></td>
  </tr>
  <tr>
    <td align="center" width="50%"><img src="screenshots/panel-music.png" alt="Now playing for a song, with the larger listening card preview and a View on Last.fm button"><br><sub><b>Music</b> uses Discord's listening layout</sub></td>
    <td align="center" width="50%"><img src="screenshots/panel-buttons.png" alt="Button 2 set to My AniList profile, with the card preview showing both buttons"><br><sub><b>Buttons</b> show up in the preview as you pick them</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="screenshots/panel-my-list.png" alt="My list as rows with covers, progress bars and +1 buttons"><br><sub><b>My list</b> records an episode with one click</sub></td>
    <td align="center"><img src="screenshots/panel-my-list-covers.png" alt="My list as a grid of covers"><br><sub>The same list as <b>covers</b></sub></td>
  </tr>
  <tr>
    <td align="center"><img src="screenshots/panel-pending.png" alt="Pending updates with the two update settings and a checked update ready to apply"><br><sub><b>Pending updates</b> can be checked and applied without replaying</sub></td>
    <td align="center"><img src="screenshots/panel-entry.png" alt="The entry editor with status buttons, counters, a score slider and one change ready to save"><br><sub><b>Your list entry</b>, edited and ready to save</sub></td>
  </tr>
  <tr>
    <td align="center"><img src="screenshots/panel-help.png" alt="Hover help for Media recognition listing every option"><br><sub>Hover help explains every option</sub></td>
    <td align="center"><img src="screenshots/panel-light.png" alt="The home page in the Light glass theme"><br><sub>Six themes, including <b>Light glass</b> and High contrast</sub></td>
  </tr>
</table>

More screens are in the [user guide](docs/user-guide.md#use-the-panel).

## AniList, MyAnimeList and Last.fm

**AniList:** open **Alt+p → Anime lists → Accounts → Connect account** and approve in your browser. No developer app or API key is needed.

**MyAnimeList:** on the same page, choose **Connect MyAnimeList** and approve in your browser. You can use it with AniList or on its own. **Tracking list** decides where updates go: AniList, MyAnimeList or both.

Then choose a **Tracking** mode:

| Mode | What happens |
| --- | --- |
| Off (default) | Nothing is counted or sent. |
| Manual | Watch time is counted, and you set progress yourself with **+1** or in the entry editor. |
| Ask | A small prompt offers the update at the threshold, at the end of the episode or before you leave. **Later** keeps it in **Pending updates**. |
| Automatic | Consecutive episodes are updated on their own, and anything unusual is asked about first. |

**Last.fm:** open **Alt+p → Last.fm → Connect Last.fm**, approve, and turn on **Scrobbling**. Tracks scrobble after half their length or four minutes. Plays made offline are sent later.

Details: [tracking guide](docs/user-guide.md#track-episodes-and-rewatches) · [Ask and pending updates](docs/user-guide.md#review-ask-updates) · [MyAnimeList](docs/user-guide.md#track-on-myanimelist) · [browse and edit your list](docs/user-guide.md#browse-and-edit-your-list) · [Last.fm](docs/user-guide.md#scrobble-to-lastfm)

## Configuration

The bundled config works out of the box, and most settings can be changed in the panel for all files, one folder or one file. Startup defaults are in `script-opts/rich-presence.conf`. The [settings reference](docs/user-guide.md#configure-startup-defaults) lists every option.

To toggle sharing with a key, add this to `input.conf`:

```ini
D script-message-to rich_presence toggle
```

The same target accepts `on`, `off`, `application_id`, `folder_filter_mode`, `folder_list` and `pause_timeout`.

## Build from source

You need CMake 3.21+, a C++20 compiler, vcpkg, Python 3.9+ and the [Discord Social SDK](https://discord.com/developers/social-sdk).

```sh
git clone --recursive https://github.com/Sirye8/mpv-rich-presence.git
cd mpv-rich-presence
# extract the Discord Social SDK into thirdparty/discord_social_sdk and bootstrap vcpkg first
cmake --preset default -DCMAKE_BUILD_TYPE=Release
cmake --build build --config Release
ctest --test-dir build -C Release --output-on-failure
```

The [build guide](docs/build.md) covers extracting the SDK, the Windows and Linux packages and releasing from a version tag.

## Documentation

| Guide | Contents |
| --- | --- |
| [User guide](docs/user-guide.md) | Every panel page and setting, recognition rules, tracking, privacy and the config reference |
| [Build from source](docs/build.md) | Prerequisites, packaging, CI and the release steps |
| [Verification](docs/verification.md) | Test suites and release checks |
| [AniList sign-in service](docs/anilist-exchange.md) | How the public sign-in works and how to host your own |
| [Shared TMDB service](docs/tmdb-metadata.md) | The metadata relay and TMDB credits |
| [Changelog](docs/changelog.md) | Every change in each version |

## License

[GNU Affero General Public License v3.0](LICENSE). Based on [mpv-rich-presence](https://github.com/goodtrailer/mpv-rich-presence) by Alden Wu; see [NOTICE](NOTICE).

<details>
<summary>Third-party notices</summary>

- [PCRE2](licenses/LICENSE-PCRE2) uses the BSD license.
- [utf8proc](licenses/LICENSE-utf8proc) uses the MIT license.
- [libwebp](licenses/LICENSE-libwebp) uses the BSD license.
- [stb](licenses/LICENSE-stb) uses the MIT license.
- [cpr](licenses/LICENSE-cpr), [nlohmann-json](licenses/LICENSE-nlohmann-json) and [zlib](licenses/LICENSE-zlib) include their own license notices.
- [curl](licenses/LICENSE-curl), the [mpv client API header](licenses/LICENSE-mpv), [SQLite](licenses/LICENSE-SQLite), [Boost](licenses/LICENSE-Boost) and [CMakeRC](licenses/LICENSE-CMakeRC) have separate notices.
- Discord's proprietary SDK is governed by the [Discord Developer Terms of Service](https://discord.com/developers/docs/legal).
- See [provider credits](docs/tmdb-metadata.md#credits) for TMDB attribution, and [NOTICE](NOTICE) for the packaged Python and Chromaprint components.

</details>
