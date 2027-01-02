# User guide

Everything mpv-rich-presence can do, page by page. For a quick overview, start with the [README](../README.md).

| Get started | Use it | Reference |
| --- | --- | --- |
| [Install or upgrade](#install-or-upgrade) | [Track episodes and rewatches](#track-episodes-and-rewatches) | [Configure startup defaults](#configure-startup-defaults) |
| [Use the panel](#use-the-panel) and [change how it looks](#change-how-the-panel-looks) | [Review Ask updates](#review-ask-updates) | [Discord, folders and recognition](#discord-folders-and-recognition) |
| [Recognize media](#recognize-media) and [answer the not-sure prompt](#when-mpv-is-not-sure) | [Scrobble to Last.fm](#scrobble-to-lastfm) | [Appearance and panel](#appearance-and-panel) |
| [Connect AniList](#connect-anilist) | [Manage privacy and saved data](#manage-privacy-and-saved-data) | [Account helper and provider access](#account-helper-and-provider-access) |
| [Track on MyAnimeList](#track-on-myanimelist) | [Edit your list entry](#edit-your-list-entry) | [Transfer panel settings](#transfer-panel-settings) |

## Install or upgrade

Close mpv and copy the package's `scripts` folder into your mpv configuration directory. On a new install, copy `script-opts` too.

| Setup | Configuration directory |
| --- | --- |
| Windows | `%APPDATA%\mpv` |
| Portable Windows | `portable_config` next to `mpv.exe` |
| Linux | `~/.config/mpv`, or `$XDG_CONFIG_HOME/mpv` when set |
| Custom | The directory selected with `--config-dir` or `MPV_HOME` |

See [mpv's file locations](https://mpv.io/manual/master/#files) for more details.

```text
mpv/
  scripts/
    rich-presence.dll       (rich-presence.so on Linux)
    mpv-rich-presence/
  script-opts/
    rich-presence.conf
```

On upgrade, keep your existing `rich-presence.conf` and `scripts/mpv-rich-presence/data.sqlite3` to preserve preferences and history. Since v2.10 the database uses WAL journaling, so while mpv runs you may also see `data.sqlite3-wal` and `data.sqlite3-shm` beside it. They hold recent changes until SQLite writes them into the database. Close mpv before you copy or back up the database, and copy all three files if they're there. Versions from v2.0 on open the same database as it is, so you can still go back to an older release. If you still have `scripts/rich-presence-conf.lua`, remove that old script so only the bundled bridge loads. The plugin can migrate saved settings and history from `rich-presence/data.sqlite3` when it first creates the new database.

The Windows x64 ZIP includes Python and Chromaprint. The Linux ZIP includes Chromaprint and uses Python 3.9 or newer from your system. Since v3.0, Python only handles accounts, list tracking and Last.fm. Recognition runs inside the plugin. Source installs can use `fpcalc` on PATH. Run the Discord desktop app and allow activity sharing to publish a card. The bundled config and public services are ready to use.

### Update from the panel

Once a day, a little after mpv starts, mpv asks GitHub whether a newer release is out. If there is one, a small message offers **Install**, **What's new** and **Later**. The **Updates** page shows your version and has **Check now**.

| Setting | What it does |
| --- | --- |
| Check for updates | On by default. Turn it off and mpv never asks GitHub by itself. **Check now** still works. |
| Install updates by itself | Off by default. Turn it on to download new versions without being asked. |

An update is downloaded and compared with the checksum of the release. If they differ, for example after a broken download, nothing is installed. The new version takes the place of the old one after you close mpv. With several mpv windows open, that is when the last one closes. Until then, **Don't install it** on the same page cancels it.

Only the program's own files are replaced. Your `rich-presence.conf`, settings, history, accounts and saved choices aren't touched. The files of the version before stay in `scripts/mpv-rich-presence/updates/backup`. If replacing them fails, they are put back, and mpv tells you the next time it starts.

GitHub sees the request like any visit to the release page, with your IP address. The title of what you play, your accounts and your settings aren't part of it.

Copies you built yourself can't be updated this way. The same goes for a `scripts` folder mpv can't write to, or one made of symbolic links. Use the package as described above.

## Use the panel

Press **Alt+p**. The panel opens on its home page:

- **Search settings** finds any setting or page by name. Press **/** or Ctrl+F, type a word such as `blur`, and press Enter for the first result.
- The card below it shows what's playing. **+1** records the next episode, **Pick the title** and **Correct match** fix a wrong title, and **Why this match?** shows how it was chosen.
- The tiles turn the common things on and off: sharing, tracking, scrobbling, hiding Discord for an hour, hiding this file, and which window shares.
- The sections are listed under the tiles.

| Home page | Arranging it |
| :---: | :---: |
| ![The home page with search, the current anime, six tiles and the sections](../screenshots/panel-home.png) | ![Edit home, with handles to drag and buttons to hide, resize and lock](../screenshots/panel-edit-home.png) |

The pencil at the top opens **Edit home page**. Drag anything to move it, or click it and use **Hide**, **Size** and **Lock** at the bottom. On the keyboard, Shift with the arrow keys moves it, Delete hides it and plus changes its size. Hidden sections can still be found with search.

**Changes are saved right away.** A small message says what was saved and has an **Undo** button. Ctrl+Z in the panel does the same, up to 40 steps back. Deleting saved data and sending something to your anime list still ask first.

Up and Down move between the rows you can use, Enter selects, and Left and Right change a choice. On other rows, Left or Backspace goes back. Tab jumps to the next group. Escape goes back, and on the home page it closes the panel. Stop on a row for a moment and its help appears, the same as on hover. The wheel and touchpad scroll without moving the selection, and you can drag the scrollbar. If a tooltip has more text, the wheel scrolls the tooltip. Click a row marked ↗ to open its link.

| Page | Use it to |
| --- | --- |
| Now playing | Inspect the current card, record the next episode, see the scrobble status and pending updates, hide Discord for an hour, correct a match or choose which window shares. Click the current title on the home page to open it. |
| Anime lists | Browse and edit your list, connect AniList or MyAnimeList, see watch time, change tracking settings or review a proposal. |
| Last.fm | Connect, turn scrobbling on, love the current track and review queued and recent scrobbles. |
| Appearance | Pick a preset or edit artwork, language, numbering, timers, links, buttons and card layouts. The preview follows each change. |
| Recognition & folders | Choose where to look, pin a match, set up the not-sure prompt and personal videos, and review saved choices. |
| Privacy & windows | Hide a card or folder, choose a publishing window or start a private session. |
| Saved data | Find saved profiles, matches, caches, timers and proposals. Review what a clear operation removes. |
| Updates | See your version, check for a newer one and install it. |
| Diagnostics | See the installed release, permission, active provider, rule source, tracking, service health and Discord publishing status. |

Rows look like what they do. The round icon at the end of a row says what it opens: a right arrow is a page, a down arrow a list of choices and an outward arrow a link. When a row changes a value, the old one is grey and the new one sits in a pill. Tinted rows run an action, and rows with no fill only show a value. Small grey labels split longer pages into groups such as **Status** and **Saved settings**. Status rows on **Privacy & windows** and **Diagnostics** carry a green, amber or red dot.

While **Now playing**, **Appearance** or a card editing page is open, a drawn copy of the Discord card appears beside the panel when the window has room. It shows the artwork and badge, the text lines, the elapsed time or progress bar, and the buttons, and it follows your edits and updates every second. Music cards use Discord's listening layout, with larger album art and a wider text column. It is drawn by mpv, so the font differs from Discord's and Discord may shorten long lines differently. The panel downloads the card's artwork from the same public links it sends to Discord.

![The panel on Now playing, with the drawn Discord card beside it](../screenshots/panel-now-playing.png)

![Now playing for a song: the preview uses the listening layout with larger album art](../screenshots/panel-music.png)

Appearance groups the card settings into **Text**, **Artwork & badge**, **Buttons**, **Timer & pause** and **Links**. Each row shows its current value.

![Appearance with its setting groups and the card preview](../screenshots/panel-appearance.png)

Select a text field to edit it in place. Use **Done** or Enter to accept, and **Cancel** or Escape to discard. Click to place the cursor, double-click to select everything, and press the cross to empty the box. Ctrl+Left and Ctrl+Right move by a word, and Ctrl+Backspace and Ctrl+Delete erase one. Ctrl+A selects everything. Ctrl+C, Ctrl+X and Ctrl+V copy, cut and paste where mpv provides clipboard access. The search boxes work the same way. Terminal-only mpv uses its text prompt.

Open **Appearance → Buttons** to choose up to two Discord buttons for the selected media layout. Each button has a **Site**: the matched provider, a specific site such as AniList, MyAnimeList, TMDB, IMDb, TVmaze, Wikidata, Last.fm, MusicBrainz or the stream page, a YouTube or Google search for the title, or a **Custom link**. If the site has no link for the current file, the button uses its **Fallback**, or is left off the card. **Label** defaults to `View on {site}` and accepts the template placeholders. A custom link must start with `https://`, and its placeholders are URL-encoded, so `https://example.com/search?q={title}` works with any title. By default, cards show one button for the matched provider, and matched music links to Last.fm with MusicBrainz as the fallback. **Restore default buttons** removes your choices for the layout. Discord shows at most two buttons with up to 32 characters each. **My AniList profile**, **My MyAnimeList profile** and **My Last.fm profile** link to your connected account for any media, with the label `My {site}`. They are off until you choose them, they make your account name public on the card, and they are left off while that account is not connected.

![Button 2 set to My AniList profile; the preview shows View on AniList and My AniList](../screenshots/panel-buttons.png)

| How others see it | In the profile sidebar |
| :---: | :---: |
| ![Discord card with View on AniList and My AniList buttons](../screenshots/discord-profile-buttons.png) | ![The same card in the Discord profile sidebar](../screenshots/discord-sidebar.png) |

Discord doesn't show your own card's buttons to you. Check them from a second account or ask a friend.

**Large image** chooses the picture on the card: the cover or album art, a TV episode still from TMDB or TVmaze, the mpv logo, a **Custom image** link, or none. **Small badge** shows the play and pause status, the icon of the site that matched the file, or nothing. **Large hover text** and **Badge hover text** accept placeholders, and the badge text can use `{status}` for the playback status.

**While paused** keeps the full card, switches to a generic mpv card, or hides the card as soon as playback pauses. **Pause timeout** hides a paused card after that many minutes for the selected media layout. Enter 0 to keep it until playback resumes. Without a value, `pause_timeout` from the conf file applies.

Choosing a preset restores its appearance defaults for the selected save scope and media layout. Choosing a preset for **All media** also resets media-specific overrides saved at that scope. Changing an appearance field marks the layout **Custom** and keeps the selected preset as its base.

Short choices are shown as tiles in the row, longer ones as a dropdown. Click a dropdown row or press Enter to open a popup beside it. The settings and scrollbar for the page stay in place. The current choice has a check mark. Use the mouse or Up and Down to move through the choices, and Enter to select. Long lists have their own scrollbar and respond to the wheel or touchpad. Press Escape, click the same setting again, or click elsewhere in the panel to dismiss the popup. When you open it with the mouse, it also closes shortly after the pointer leaves both the setting and the popup. Each page remembers its **Save for** scope across navigation and restarts. If a file or folder scope is unavailable, open suitable media or explicitly choose another scope before saving.

To open a page from the mpv console, use `script-message-to mpv_rich_presence menu Appearance`.

**Diagnostics** shows the installed release and the state of each part, each with a colored dot: the Discord connection, settings, the SDK, the Python helper, the AniList and MyAnimeList accounts, the TMDB relay, the AniList sign-in service and MyAnimeList. **Tracking list** says where your progress goes. Under **This file**, **Recognition set by**, **Match set by** and **Appearance set by** say whether the playing file uses a rule for this file, this folder, all media or `rich-presence.conf`.

![Diagnostics with the release, both accounts connected, and the services including MyAnimeList](../screenshots/panel-diagnostics.png)

## Change how the panel looks

Everything here is under **Panel look**, on the home page or in **Appearance**. It applies to all mpv windows.

| Panel look | Light glass |
| :---: | :---: |
| ![Panel look with the theme, accent, opacity, blur and motion settings](../screenshots/panel-look.png) | ![The home page in the Light glass theme](../screenshots/panel-light.png) |

**Theme.** **Frosted glass** is the default: a strong, soft blur under a light dark tint. **Light glass** is the same with a near-white panel. **Dark glass** was the default before v3.0. **Midnight** is translucent deep blue, **Graphite** is opaque charcoal, and **High contrast** is opaque black with white text and a yellow accent. **Follow Windows light and dark** switches to Light glass while Windows is light. A theme you saved in an older version stays as it was.

**Accent from** decides where the color of buttons and highlights comes from: the cover of what's playing, the theme, Windows, or your own color. **Cover, now playing only** colors just that card. Colors from a cover are adjusted until they are easy to read.

**Opacity and blur.** Opacity goes from 40 to 100%, blur strength from 2 to 32 pixels. The video behind the panel blurs on `vo=gpu-next`. Subtitles and signs behind the panel are blurred too. That needs mpv 0.40 or newer. Older versions get a darker panel while subtitles are on, and so do plain subtitles on black bars above or below the video, unless `blend-subtitles` is on. Other outputs keep the transparency, and the glass themes get a darker tint there. **Frosted** gives the softest blur for the least GPU work. **Classic**, **Gaussian** and **Box** are the older filters. Changing a color, the opacity or the blur turns the theme into **Custom**. **Restore panel theme defaults** goes back to Frosted glass.

**Motion.** **Springy** (the default) bounces a little, **Calm** moves without bouncing and **Off** changes everything at once. **Speed** is relaxed, normal or fast. **Rise under the pointer** lifts buttons you point at. **Magnetic** pulls a dragged panel to the edges and the middle of the window. `menu_animations=no` in the conf turns all motion off.

A change of the look morphs in while you watch: colors, glass, corners, font, density, panel size, card size and place. Several changes at once move together, and a change on the way goes on from what is on the screen. With **Off** it is there at once.

**Set video shaders aside** is off by default. The panel can't move while a heavy video shader from your mpv settings works on a frame, so on 4K video, for example, it stays below the refresh rate of your screen. With this on, they pause while the panel is open and come back when it closes. Until then the video can look slightly softer. Light shaders are left alone. It helps on 4K video at 60 frames a second too, where heavy shaders leave little time for the panel.

**Card preview size.** The drawn Discord card on **Now playing** and the card pages can be small, medium or large. It sits beside the panel, or below the rows when the window is too narrow.

mpv normally draws the panel only when the video has a new frame. To keep it smooth during playback, mpv also draws it between two frames while the panel, a prompt or a message is open, at the refresh rate of your screen. Where the graphics card has time for it, each frame of the video is shown several times as well. No frames are made up, and the sound stays in sync. In mpv's statistics you may see a filter named `rich-presence-pace` and a refresh rate of 1000 Hz during that time. With mpv-aura-osd next to it, the filter can be the one from there. Both go away within a second of closing, and you don't need to change anything in `mpv.conf`. If your computer can't keep up, there are fewer repeats first, and then the panel moves at a half or a third of the refresh rate, so that the video stays smooth. It tries the full rate again a little later. With motion off, or with a `video-sync` mode that already follows the screen, none of this is used.

**Size and place.** Drag the panel by its title and resize it at any edge or corner. Ctrl with the mouse wheel zooms from 60 to 200%. Double-click the title to reset the place, or an edge to reset the size. **Density → Compact** fits more rows on screen.

- **Remember position** is on by default. The panel and the pill come back where you left them, at the same place in a window of any size. Turn it off and they open in the place chosen in **Panel position** and **Pill place** every time.
- **Lock position**, **Lock size** and **Lock home page** keep each of them as they are. **Lock everything** does all three. After you drag something, the message offers **Lock** beside **Undo**.

**Prompts appear** decides where mpv asks and tells you things. **In one pill** is the default: a small pill at the top center that grows when it has something to ask. **In own corners** gives each prompt its own corner. Two prompts on the same side then take turns.

![The home page in the High contrast theme](../screenshots/panel-high-contrast.png)

### Together with mpv-aura-osd

If [mpv-aura-osd](https://github.com/Sirye8/mpv-aura-osd) runs in the same mpv, the two work together without any setup. Each works the same as before without the other, and nothing about the link shows then.

- The panel and the prompts look like the menus of mpv-aura-osd: the same colors, glass, corners, font, text size and motion. **Panel look** then shows mpv-aura-osd's own options, such as its theme, accent, tint and roundness. Change them there or in mpv-aura-osd, it's the same setting. The zoom, width, height and density of the panel stay yours.
- To keep your own theme, turn off **Follow mpv-aura-osd's look** under **Panel look**. What you had chosen before comes back.
- mpv-aura-osd gets the title, episode and cover of what's playing, so it doesn't have to look them up again. In a private session, and for a file or folder you hide or exclude, it only learns that the file is private. With Discord sharing off and no tracking either, nothing is looked up, so mpv-aura-osd gets no title.
- A file you make private in mpv-aura-osd is private here too: nothing about it is shared, looked up, tracked or scrobbled until you turn that off there or the file closes. The panel says where it comes from. A file you hid here stays hidden either way.
- A video you play from a torrent there is matched by its file name, like a file on your disk.
- When you open a page from mpv-aura-osd's menu, going back from it returns there.

Without mpv-aura-osd, the **Updates** page has **Get mpv-aura-osd**. It first shows the version, the size and where it comes from, and downloads it only after you confirm. Files you already have stay as they are, including an `aura.conf`. The page then lists what is left for you to do: mpv-aura-osd needs `osc=no` in `mpv.conf`, and other controls such as uosc have to be taken out of `scripts`.

The covers mpv-aura-osd shows are saved in `scripts/mpv-rich-presence/covers`. The newest 200 are kept, and clearing all caches or **Reset everything** removes them.

## Recognize media

For videos, **Automatic** compares anime on AniList with films and shows, and scores every title on what is known about the file: how well the name fits, the year, the length, the season and episode, and how well known the title is. The best one is used. A name can have a few wrong letters, missing spaces or a different spelling and still be found. For anime, sequels and split seasons are followed to the right entry, so `Show - 28` can become episode 3 of its second season.

Recaps, `.5` episodes, OVAs and specials are matched too. If one has its own AniList entry, that entry is used. If not, it's shown under the series but never counted as an episode by itself.

**Why this match?** on the home page shows the titles that were compared and the points that spoke for and against each one.

![Why this match, with the titles that were compared](../screenshots/panel-why.png)

**Diagnostics → Recognition status** shows whether a lookup is still running, found a match, finished with local metadata, or ran into a service that's down.

If a file has no usable title, the folder names are used. For example, `Example Show/S02E04.mkv` supplies the show title and a specific episode. A year in the folder name, such as `Example Film (2024)`, tells remakes apart. Lookups send the cleaned title and the year, never the full path.

### When mpv is not sure

Sometimes two titles fit a file almost equally well. mpv shows its best guess on Discord and asks you with a small prompt.

![Which one is this? with five shows called Utopia, their covers, years and ratings](../screenshots/panel-pick.png)

| Button | What it does |
| --- | --- |
| A title, then **This one** | Uses that title. The choice is saved for every episode of the series, or for this file only: **Remember for** decides. |
| More | Shows titles that fit less well. |
| None of these | Search for the title yourself, as anime, film, TV show or music. That answer is saved too. |
| Never this file, Never this series | Shows only the plain file name, without a cover, lookups or tracking. |
| Ignore | Keeps the best guess and doesn't ask about this series again until mpv closes. |
| × | Keeps the best guess for this file. The next episode may ask again. |

"19 ratings" is how many people have rated a film or show on TMDB. "On 439 lists" is how many AniList users have an anime on their list.

The prompt never takes the keyboard away from mpv. While it's open, updates for your anime list wait. After 30 seconds it closes and the best guess stays. Press **Alt+i** at any time to open the same list for the current file, even when mpv was sure.

A saved choice belongs to the folder and the series name together, never to a folder alone. Other files in a mixed folder such as Downloads aren't touched. **Recognition & folders → Saved choices** lists them all. You can change one, forget it or leave the title unrecognized, and undo any of that.

**Recognition & folders → Not-sure prompt** has the settings: turn it off, ask more or less often, ask only about videos or only about music, show a list or a grid, how many titles, and how long it stays.

### Personal videos

Phone, camera and screen recordings are recognized by their names, tags and length, and are left alone: the card shows the plain file name and nothing is looked up. **Recognition & folders → Personal videos** can make mpv ask about them, or treat them like any other file. You can also add folders whose videos are never looked up, whatever they are called.

### Streams and services

A stream from a player's own server on this computer, such as Stremio's `http://127.0.0.1:<port>/...` links, is matched like a file when its title is a video file name such as `Show.S01E02.mkv`. Other network streams keep the stream layout and are not looked up.

| A movie | A TV episode |
| :---: | :---: |
| ![Now playing for Interstellar, matched on TMDB with poster and year](../screenshots/panel-movie.png) | ![Now playing for Severance S01E02, matched on TMDB](../screenshots/panel-tv.png) |

Anime is matched on AniList only. Kitsu helps with the spelling of hard names. Movie and TV lookup prefers TMDB, with Wikidata and TVmaze as fallbacks. A list of well-known titles ships with the plugin, so a misspelled name can be corrected without a request. Air-date episodes use TVmaze. For music, the card starts with local tags. MusicBrainz checks title, credits, duration and release edition, and Cover Art Archive supplies public artwork when available. An embedded cover stays in mpv. If the music tags are incomplete or inconclusive, the plugin can send a Chromaprint fingerprint and the track duration to AcoustID. The audio file stays on your device.

AniList catalog pages and entries, and TV catalog searches, can be reused across launches. A TV series search can serve several episodes while each file still resolves its own episode. The default catalog cache keeps successful responses for 24 hours and empty searches for five minutes. Expired data is fetched again. Use **Refresh match** to request fresh metadata, or **Saved data → Saved caches** to clear local cache records. Music artwork can arrive after the first Discord card. Switching tracks discards artwork results for the previous track.

To classify a directory, open a file inside it and choose **Recognition & folders → Save for → folder**. Then choose **Media recognition**. The rule also covers its subfolders.

| Choice | Lookup |
| --- | --- |
| Automatic | Anime, films and shows are compared for video. Music services for audio. |
| Anime | AniList, with the local title on a miss. |
| Movies & TV | Skips AniList. A season and episode or an air date means TV. Other names are compared with both. |
| Movies | TMDB movies with Wikidata fallback. |
| TV | TMDB TV with TVmaze fallback. |
| Original | AniList for anime and local titles or tags for other media. |
| Local only | Use local titles and tags. A saved manual match can still apply. |

![Hover help for Media recognition, listing every choice](../screenshots/panel-help.png)

To correct a match, choose a **Search provider** and select **Search**. The current title is filled in, so you can edit it or search right away. **Enter ID or link** accepts an `anilist.co`, `themoviedb.org` or `tvmaze.com` link, or a numeric ID for the chosen provider. TMDB and TVmaze IDs show the entry for review before it is saved.

The effective order is file, nearest matching folder, global panel setting, then `recognition_source` in the conf file. Choose **Inherit recognition source** to remove a rule. Saved match corrections still apply. **Fingerprint this file** runs an explicit AcoustID lookup on local audio.

**TV folder rules** and **Local metadata files** are off by default under **Recognition & folders**. A TV folder rule reuses the selected series only for matching titles in that folder. Each file resolves its own episode. Choose **Dedicated folder** only for a single-series directory if files such as `S02E04.mkv` should use the rule. Conflicting titles use regular recognition. Legacy folder-wide TV cards can be inspected in **Saved data**. Create a new rule to replace one.

With **Local metadata files** enabled, place a file such as `Loki.S02E04.mpv-rp.json` next to `Loki.S02E04.mkv`. Use `{"kind":"tv","tmdb":84958,"season":2,"episode":4}`. For a movie, use `kind` set to `movie` and its numeric TMDB ID. Titles you picked yourself still take precedence.

The same option reads `.nfo` files kept by Kodi, Jellyfin and Plex: `<file>.nfo`, `movie.nfo`, and `tvshow.nfo` in the folder or the one above it. A TMDB ID selects the entry directly. Otherwise the title, year, season and episode guide the search. A `.mpv-rp.json` file takes priority. **Now playing → Why this match?** shows which file supplied each field. With **Save for → folder**, **Recognition & folders** shows how many media files a folder rule covers.

If two unrelated titles have the same name and nothing tells them apart, mpv shows the plain file name and asks. To correct only the episode number, use **Now playing → Correct episode**. Previously recorded time stays with its original episode.

You can override the bundled provider access with `tmdb_key` or `acoustid_key`. See [shared TMDB setup](tmdb-metadata.md) for deployment details.

**AcoustID fingerprinting** is **Automatic** by default. Choose **Ask** to approve each track: when tags and MusicBrainz leave a local track unresolved, **Fingerprint this file** appears under **Now playing**. Choose **Off** to never fingerprint automatically.

For streams, **Appearance → Card text** with the **Streams** layout has separate **Stream channel**, **Stream title** and **Stream link** switches.

## Connect AniList

Open **Alt+p → Anime lists → Accounts → Connect account**, then approve on AniList in your browser. Check the account name and avatar on the next page and choose **Connect**. The page reports when mpv has saved the connection. Use **Use another account** if the profile is wrong, switch on AniList, and reconnect from mpv. You can cancel from the browser or the Accounts page. **Connect for this session** keeps the credential in memory until the account helper exits.

Select **Account** on the Accounts page to open your profile in the default browser. The row shows your avatar when its image is available.

![Anime lists page with the anime that is playing, My list, Undo last change, the connected accounts and watch time](../screenshots/panel-anilist.png)

Windows uses Credential Manager for a saved sign-in. Linux can use Python keyring with Secret Service. If credential storage is unavailable, sign-in lasts for the worker session. **Disconnect** removes the local credential. Use AniList's connected app settings to revoke access remotely.

The project uses a Cloudflare relay and a Netlify function for the authorization-code exchange. After sign-in, mpv contacts AniList directly for account and list requests. See [public sign-in deployment](anilist-exchange.md).

To use a personal app, register a separate client in [AniList developer settings](https://anilist.co/settings/developer) with the redirect `http://127.0.0.1:47653/callback`. Set `anilist_personal_client=yes` and `anilist_client_id` to its public ID. Enter the secret on the local callback page. Keep secrets and access tokens out of the conf file. The bundled client ID uses the public callback.

## Track on MyAnimeList

Open **Alt+p → Anime lists → Accounts** and choose **Connect MyAnimeList**. Approve mpv-rich-presence on MyAnimeList in your browser. The browser comes back to `http://localhost:47654/callback`, and mpv keeps the sign-in in the operating system's credential store, the same as AniList's. No client secret is involved.

**Tracking list** decides where your progress goes:

| Tracking list | What happens |
| --- | --- |
| AniList | Only AniList is updated. A connected MyAnimeList account is left alone. |
| MyAnimeList | Only MyAnimeList is updated. Anime is still matched through AniList's public catalog, which needs no sign-in. |
| Both | One review updates both lists. This is the default when both accounts are connected. |

Everything in [Track episodes and rewatches](#track-episodes-and-rewatches) works with any of the three. With both lists:

- Watching never lowers progress on MyAnimeList, except when a rewatch starts. An edit you make by hand goes to both lists as it is, even when it lowers progress.
- If AniList can't be reached, MyAnimeList is still updated, and the other way around. Updates for MyAnimeList wait under **Waiting MyAnimeList updates** and are tried again every few minutes. Select the row to send them now. They survive restarts and an expired sign-in: choose **Reconnect MyAnimeList** and they go out.
- The two sites sometimes count a season's episodes differently. Each list keeps to its own count.
- If an anime has no MyAnimeList entry, it's skipped and the message says so.

**When the lists disagree** decides what happens when the episode count, status or score is different. **Ask** shows both values with **Use AniList values** and **Use MyAnimeList values**. **AniList wins** and **MyAnimeList wins** copy the values when the entry is read, but never lower progress on their own. A score only counts as different when rounding can't explain it, so 85 on AniList and 9 on MyAnimeList agree. If the anime is on only one of the lists, its entry page offers to add it to the other.

![AniList and MyAnimeList with different episode counts and scores, and a choice of which values to use](../screenshots/panel-lists-differ.png)

**Disconnect MyAnimeList** removes the sign-in from this device and drops updates that are still waiting. Your lists stay as they are. To revoke access completely, remove the app in your MyAnimeList account settings.

## Browse and edit your list

**Anime lists → My list** shows everything on your list, not only what's playing. The buttons at the top choose the status, the order (last updated, title or score), rows or covers, a search by any of the anime's titles, **Undo** and **Refresh**. The list shows 40 anime at a time. mpv keeps it for ten minutes before reading it again, and **Refresh** reads it right away.

| Rows | Covers |
| :---: | :---: |
| ![My list as rows, each with a cover, the progress and a +1 button](../screenshots/panel-my-list.png) | ![My list as a grid of covers with progress bars](../screenshots/panel-my-list-covers.png) |

- **+1**, or the **+** key on a selected row, records the next episode without opening the entry. Planned, paused and dropped anime move to Watching, and the last episode completes the anime.
- Select an anime to open its entry. You can edit it while something else is playing.
- With both accounts connected, My list shows your AniList list. Edits still go to both sites.
- In a private session My list is paused.

## Edit your list entry

Select the anime on **Now playing**, **Anime lists** or **My list**. Change what you want, then choose **Save**. Stop on **Save** for a moment to see every change. If the entry changed on the site in the meantime, mpv shows the new values instead of overwriting them. A jump of more than one episode asks first when **Step through episodes** is on, because each episode gets its own activity.

![The entry editor with status buttons, episode and rewatch counters, a score slider and one change ready to save](../screenshots/panel-entry.png)

| Row | Notes |
| --- | --- |
| Status, Episodes watched | Select a number to type it. Choosing **Completed** also sets the last episode, unless you picked a number. |
| Score | In your scoring system, see below. Drag the slider, use Left and Right, or select the row to type. A mark shows the saved score. |
| Rewatches | How often you finished a rewatch. |
| Start date, Finish date | **Today**, a typed date or **Clear**. A year, or a year and month, is enough. |
| Notes | Under **More fields**, like the rows below. Line breaks show as ↵ while you edit. MyAnimeList calls these comments and can shorten long ones. mpv tells you when it does. |
| Private, Hide from status lists, Favourite | AniList only. |
| Priority, Tags | MyAnimeList only. |

**Discard edits** drops your changes. When the anime isn't on your list yet, choose a status and then **Add to list**. **Remove from AniList**, **Remove from MyAnimeList** and **Remove from both lists** delete the entry on the site after a confirmation.

**Undo last change** puts back what your list had before the last change mpv made, on every list it went to. That includes episodes recorded by tracking and entries you removed. It covers one change, and it does nothing if the entry was changed again since. A removed entry comes back without its custom lists and advanced scores, and undo doesn't delete posts from your activity feed.

**Score format** starts on **Same as my AniList account**. mpv reads the setting each time it reads your entry, so a change on AniList is picked up by **Refresh list entry**. You can choose another format for mpv alone:

| Format | Choices | Sent to MyAnimeList |
| --- | --- | --- |
| 100 points | 0 to 100, in steps of 1 | 85 becomes 9 |
| 10 points with decimals | 0 to 10, in steps of 0.1 | 7.5 becomes 8 |
| 10 points | 1 to 10 | The same number |
| 5 stars | 1 to 5 | 4 stars becomes 8 |
| 3 smileys | Sad, neutral, happy | 4, 6 or 9 |

MyAnimeList only has 1 to 10, so with MyAnimeList alone there is no format to choose.

## Scrobble to Last.fm

Open **Alt+p → Last.fm → Connect Last.fm** and approve mpv-rich-presence in your browser. The session is kept in the operating system's credential store. Choose **Connect for this session** to clear it when mpv closes. Scrobbling starts **Off**. Turn on **Scrobbling** for all files, a folder or a file with **Save for**.

Recognition is unchanged. Last.fm receives the artist, title and album that MusicBrainz or AcoustID matched, with their MusicBrainz IDs, or the file's tags when there is no match.

- A track longer than 30 seconds scrobbles after half its length or four minutes of real listening, whichever comes first. **Scrobble point** can require 25, 50, 75 or 90 percent instead. Pauses, buffering and seeks add no time.
- **Now Playing updates** shows the current track on your profile. **Scrobble while hidden** keeps scrobbling when Discord sharing is hidden or off. **Scrobble music videos** includes videos tagged with an artist and title.
- Private sessions, excluded folders and the folder filter always block scrobbling.
- Plays made offline wait in **Queued scrobbles** and are sent later with their original time. Select the row to send them now. **Recent scrobbles** lists the last 20 plays and whether Last.fm accepted them.
- **Love on Last.fm** appears on **Now playing** and the Last.fm page for the current track.
- Card templates can use `{plays}` for your play count and `{loved}`, which shows Loved for a loved track. They are read from Last.fm only when a template uses them.

**Disconnect** removes the session from this device. You can keep queued scrobbles for a later connection with the same account or clear them.

| The Last.fm page | The card for a song |
| :---: | :---: |
| ![Last.fm page with the connected account and scrobble status](../screenshots/panel-lastfm.png) | ![Discord card: Listening to Bring Me to Life with a View on Last.fm button](../screenshots/discord-music.png) |

## Track episodes and rewatches

If MyAnimeList is your only list, everything said about AniList here applies to MyAnimeList.

| Tracking mode | Behavior |
| --- | --- |
| Off | Stop counting. Previously saved time stays available. |
| Manual | Count real playback time. Edit progress yourself in the panel. |
| Ask | Count time and open a review when a ready update reaches the configured timing. |
| Automatic | Advance confirmed consecutive episodes at the threshold. Review episode gaps, new entries, required status changes and detected extras before leaving. |

- **Threshold** accepts whole minutes from 1 to 1440 and defaults to 15. A minute at 2× counts as one minute. Pauses, buffering, seeks and long observation gaps add no time.
- **Episode watch time** shows real playback time for the current viewing cycle. **Watch started** and **Last watched** show the first and latest credited playback times on the local clock, when recorded.
- **Resume unfinished time** is on by default and continues from a saved counter when you reopen an episode. Windows playing the same episode for the same account share that record.
- **Measure unique footage** is off by default. Turn it on to see how much distinct footage you watched in this cycle. Replaying a scene counts once in this measure. Elapsed watch time and the AniList threshold continue to count real playback time.
- **Keep offline proposals** is off by default. Turn it on to save eligible updates locally while AniList is unreachable and review them after refreshing the list entry.
- **Fill in start and finish dates** is off by default. With it on, the first update that records an episode sets today as the start date, and completing the anime sets today as the finish date. Only empty dates are filled. A date already on AniList is never changed.
- **Ask for a score when completed** is off by default. With it on, completing an anime that has no score adds a reminder to the update message. You can set the score any time in the [entry editor](#edit-your-list-entry).

Open the entry and use the minus and plus buttons beside **Episodes watched**, or Left and Right on that row, to adjust the count, then choose **Save**. **+1** on **Now playing** and **Anime lists** records the next episode right away. mpv reads the entry again before saving. Changing only the episodes keeps your score, notes and repeat count. To change those, [edit the list entry](#edit-your-list-entry).

Watch tracking uses the matched AniList entry and its resolved season-relative episode number. It needs one identifiable episode. For an entry outside Watching or Rewatching, the first eligible update offers to switch it to Watching or retain the current status. If you keep the status, Automatic mode can advance consecutive episodes until the status changes. A new list entry needs approval.

A film counts as one episode, so a watched film can be marked as completed.

For a `.5` episode, recap, special, episode range or unclear season number, Automatic shows a review before leaving. **Continue** leaves progress as it is. **View AniList entry** opens the matched title for a manual decision. A review with an eligible whole episode can still offer an explicit progress update.

An entry already marked Rewatching gets its own viewing cycle. Turn on **Rewatch tracking** to offer a new cycle after watching episode 1 of a completed anime. Starting the cycle needs approval because it restarts AniList progress. Reaching the known final episode completes the rewatch and adds one to the repeat count. An unknown total can continue in Rewatching. Use **Start new viewing cycle** to reset local counters and pending updates for the matched entry.

After you watch through the known final episode, the plugin clears that account's local timers, cycles, history, and pending or skipped updates once it confirms **Completed** on AniList. The same applies after a finished rewatch. The plugin needs tracked playback near the end and a confirmed list entry before it clears anything. You can refresh the list entry in mpv if you mark it Completed on AniList yourself. The remote list entry, saved settings and match corrections stay available.

## Review Ask updates

| Ask timing | When it opens |
| --- | --- |
| At threshold | As soon as a proposal is ready. Playback continues. |
| End of episode | At natural playback completion, before the playlist advances. |
| Before leaving | At natural completion or when a standard quit or playlist binding would leave the episode. |

![The Ask prompt offering Update AniList, Skip this episode and Later](../screenshots/panel-ask.jpg)

With **Before leaving**, the player stays responsive while a quit or playlist action waits for your decision. At natural completion, the last frame stays visible so mpv can still draw overlays and process input. After your choice, mpv resumes the requested action. **Later**, **×**, Escape, and a timed dismissal leave the proposal in **Pending updates**. **Skip this episode** clears the proposal for the current cycle. Each update in **Pending updates** shows what it waits for: **Ready** while its episode plays, **Play to apply**, **Needs a refresh** when AniList could not be read, **Conflict** when your list changed since, or **Unconfirmed** when an earlier send could not be confirmed. **Check now** reads your list again. The **Anime lists** page also shows which window is counting watch time and which one publishes to Discord.

You can also apply a pending update without playing its episode. Select **Review now** to read your AniList entry again. When it still matches, the update shows **Checked** and its apply action, which asks for confirmation as usual. Only the newest update for each anime can be applied, because AniList keeps one progress number per anime. Older ones show **Covered by episode N** and are recorded with it. Two settings at the top of **Pending updates** decide what the check does:

- **If already on AniList**: **Label it** (default) shows **Already on AniList** with a **Remove** action. **Remove it** clears the update right away. Progress is never lowered.
- **If changed on AniList**: **Rebuild the update** (default) recomputes the change from your current entry with the same rules as playback and shows it as **Rebuilt** for you to confirm. **Mark as conflict** shows **Changed on AniList** and leaves it for playback or Skip. A changed rewatch count always needs playback.

![Pending updates with the two settings and a Checked update ready to apply](../screenshots/panel-pending.png)

**Step through episodes** on the Anime lists page is on by default. When progress moves up by more than one episode, for example from 1 to 5, each episode is sent in turn so your AniList activity lists every episode you watched. Each takes about 4 seconds to stay within AniList's rate limit. A final status such as Completed is set with the last episode. If a step fails, the episodes already sent stay saved and the update keeps the rest for review. Turn it off to send the final number in one update. While it runs, **Now playing** and the Anime lists page show **Updating AniList** with the episode in progress, and **Cancel update** stops after that episode. If AniList asks to slow down, every open mpv window waits as long as AniList asks, up to a minute, and then carries on. Requests are also spaced out when AniList reports that only a few are left for the minute. **Now playing** also shows **Pending updates** with a count when updates are waiting.

**Retry when AniList is busy** is off by default. When AniList refuses an edit or a removal because of its request limit, mpv waits as long as it asks, up to a minute, and sends it again. After the third refusal you see the error. Don't close mpv while it waits, or the edit is lost.

- **Ask prompt position** and **Before leaving position** apply when **Panel look → Prompts appear** is set to **In own corners**, and are hidden otherwise.
- **Ask prompt timeout** defaults to 30 seconds. Choose a preset, enter a custom 5 to 300 seconds, or select **Never** to wait for a choice.

The standard left-click Next and Previous buttons in mpv's OSC and the standard `next` and `prev` controls in uosc use the same review route. **End of episode** still waits for natural completion. If you leave before that and return, an eligible pending proposal can appear at the end.

Direct commands from custom OSC controls, other scripts or IPC can leave immediately. The proposal stays in **Pending updates**. Route a custom Next or Quit control through the review binding to make it wait in **Before leaving**. For example, in `input.conf`:

```ini
Ctrl+n script-message-to mpv_rich_presence review-before "playlist-next weak"
Ctrl+q script-message-to mpv_rich_presence review-before "quit-watch-later"
```

## Manage privacy and saved data

**Privacy & windows** can hide only the card, switch to a generic card, or start a private session that stops both lookups and tracking. Folder exclusions and private sessions take precedence. **Track while hidden** lets AniList continue when Discord sharing is off and the file is otherwise eligible. A new or resumed file can claim Discord unless another player is pinned. The **Discord status** row names the rule that decides sharing, for example **Hidden by privacy for this folder**, **Blocked by an exclusion** or **Hidden for 45 more min**. If another mpv window briefly locks saved data, the status shows **Saved data busy · retrying** and recovers on its own.

![Privacy & windows with the Status group, saved settings and This window actions](../screenshots/panel-privacy.png)

**Hide Discord** hides this window's card for 15 minutes, an hour, three hours, a custom number of minutes, or until the window closes. While it is hidden, **Hidden until** shows when sharing returns and **Resume Discord now** ends it early.

Open **Folder filters** from **Privacy & windows**. Review whether the current file passes, choose a filter mode, and add or remove folders. These edits apply across mpv windows and override the conf. **Restore conf filter** returns both settings to their file values. An exception can allow just the open file or all local files in the current window until it closes. Exceptions still honor private sessions and separate exclusions.

![Saved data with counts for profiles, matches, caches and AniList, Last.fm and MyAnimeList records](../screenshots/panel-saved-data.png)

**Saved data** groups profiles, matches, caches, the current account's AniList records, Last.fm scrobbles and waiting MyAnimeList updates. Open a category to search or clear its entries. Metadata cache rows show their provider and expiry rather than the internal key. Hover for the key and the effect of clearing the record.

**Watch data retention** defaults to three 30-day months since the last activity in each cycle. The helper removes expired timers, cycles, history and pending or skipped updates while mpv is running. Enter `0` to keep inactive cycles indefinitely. Completion cleanup still applies. Older records with usable timestamps keep those dates. Undated records start their retention period when the helper first checks them.

**Release idle Discord pin** is off by default under **Privacy & windows**. Turn it on to release a window's exclusive pin when playback ends, sharing becomes unavailable, or the pause timeout expires. Pin the window again if you want to reclaim it.

The database lives in `scripts/mpv-rich-presence/data.sqlite3` under your config directory. **Clear watch** resets the affected counters and removes their pending proposals and skips. **Reset all watch data** clears watch timers, viewing cycles, cached list entries, local history, pending updates, and skips for every account on the install. Your saved settings, match rules, metadata cache, and AniList sign-in remain available. AniList keeps any progress already saved to your remote list. If playback continues with tracking enabled, new watch time starts from zero. **Reset everything** also clears settings, matches, and caches, disconnects AniList, and restores the conf defaults.

## Transfer panel settings

Open **Alt+p → Saved data → Settings transfer**. **Export settings** writes a JSON backup to an absolute path you choose. **Import settings** replaces matching saved profiles and rules and keeps other existing settings. Backups include global, file, and folder settings, plus saved match rules, the titles you picked and your personal folders. File and folder paths must still match your library on the receiving install. The backup omits account credentials, watch data, caches, and `rich-presence.conf`.

Settings transfers support releases starting with v2.0.0. An older release can read a v3.0 export, but leaves out the titles you picked. The JSON uses a versioned format. Settings an older build cannot apply are kept for a future re-export and listed in the import result. For v2.0.0, use the migration script from a newer ZIP with Python and close mpv before running it. First open and close the older install once so it creates its database.

```text
python /path/to/settings_transfer.py export /path/to/data.sqlite3 /path/to/settings.json
python /path/to/settings_transfer.py import /path/to/data.sqlite3 /path/to/settings.json --target 2.0.0
```

Use the script at `scripts/mpv-rich-presence/modules/settings_transfer.py` in the newer ZIP. Quote any path with spaces. The Windows ZIP includes an interpreter under `scripts/mpv-rich-presence/runtime/python.exe`. Use the database for the install you are moving settings to or from. Use the panel on releases that include the transfer controls.

Close all mpv instances before removing the plugin folder. The current account helper exits with the player, including when the player is forcibly stopped. If an older installation left a Python process behind, close the helper whose command line points to this plugin's `modules/backend.py`, then remove the folder.

## Configure startup defaults

Edit `script-opts/rich-presence.conf` in your mpv config directory and restart mpv. The tables show the settings in the [shipped config](../script-opts/rich-presence.conf). Saved panel overrides can take precedence for appearance, recognition and panel position.

### Discord, folders and recognition

| Setting | Default | What it does |
| --- | --- | --- |
| `application_id` | Bundled Discord application | Use the bundled value or enter the numeric ID of your own Discord application. A blank or invalid ID disables Discord publishing. |
| `on` | `yes` | Starts Discord sharing. Set `no` to start with sharing off. **Track while hidden** can separately permit lookups for eligible AniList tracking. |
| `folder_filter_mode` | `disabled` | Use `whitelist` to allow only listed folders or `blacklist` to exclude listed folders. The filter covers subfolders, Discord sharing and lookups. An empty whitelist allows no files. An empty blacklist excludes none. |
| `folder_list` | Empty | Absolute folder paths separated by semicolons. Quotes are optional. For example, `D:\Anime;E:\Videos\Movies`. |
| `recognition_source` | `auto` | Pick the default recognition mode. Library choices are `auto`, `anime`, `movie-tv`, `movie`, `tv`, `original` and `local`. Provider-specific values are `tmdb-movie`, `tmdb-tv`, `tvmaze`, `wikidata`, `musicbrainz`, `acoustid` and `stream`. See [Recognize media](#recognize-media) for the library choices. |
| `pause_timeout` | `1800` | Seconds of paused playback before Discord hides the card. Use `0` to disable the timeout. |

### Appearance and panel

| Setting | Default | What it does |
| --- | --- | --- |
| `appearance_preset` | `original` | Choose `original` for the standard card, `clean` for fewer details, `detailed` for more metadata, or `private` for a generic card. Preview these in **Appearance**. |
| `menu_key` | `Alt+p` | Shortcut that opens the panel. Use an mpv key name. |
| `pick_key` | `Alt+i` | Shortcut that opens the list of titles for the current file. |
| `menu_scale` | `1` | Positive size multiplier for the panel and Ask popup. For example, `0.9` is smaller and `1.2` is larger, subject to available window space. |
| `menu_animations` | `yes` | Enables motion in the panel and the prompts. Set `no` to turn all of it off, including what keeps it smooth between two video frames. **Panel look → Motion** has the finer choices. |
| `panel_blur` | `yes` | Blurs video behind the main panel on `vo=gpu-next`. Set `no` to keep only translucency. |
| `catalog_cache_hours` | `24` | Successful AniList and TV catalog disk-cache lifetime, from 0 to 168 hours. Zero disables disk reuse for these catalog responses. The in-memory AniList cache and other provider caches still apply. |
| `panel_position` | `top-left` | Choose `top-left`, `top-center`, `top-right`, `bottom-left`, `bottom-center` or `bottom-right`. The panel's **Config** option uses this setting. A place you dragged the panel to comes first. |

### Account helper and provider access

| Setting | Default | What it does |
| --- | --- | --- |
| `python` | Auto | Uses bundled Python on Windows when present. Otherwise it runs `python` on Windows or `python3` on Linux. Set the executable path to use a different Python 3.9+ interpreter. |
| `anilist_client_id` | Bundled AniList client | Set a different public numeric client ID only when using your own application. |
| `anilist_personal_client` | `no` | Set `yes` and leave `anilist_exchange_url` empty to use a personal client with the localhost callback. Enter the client's secret on the local sign-in page. |
| `anilist_exchange_url` | Empty | Uses the bundled exchange with the bundled client. For a self-hosted exchange, enter its HTTPS origin without a path or trailing slash, and set the matching `anilist_client_id`. |
| `tmdb_key` | Empty | Uses the shared TMDB service. To make direct requests, enter your TMDB **API Read Access Token**. |
| `acoustid_key` | Empty | Uses the bundled AcoustID application key. Set your own application key to override it. |

Keep provider overrides in your local config. Use the browser sign-in flow for AniList secrets and tokens.

Appearance templates support `{title}`, `{artist}`, `{album}`, `{episode}`, `{original}`, `{group}`, `{channel}`, `{details}`, `{state}` and `{year}`. Separate optional pieces with a vertical bar, for example `{artist}|{title}`. A piece is skipped when its fields are missing. Editing a template or button label in the panel opens a text page with **Insert placeholder**, which lists only the fields the selected media layout can fill, and a **Check** row that flags unknown placeholders before you keep the text. Braces inside a title or artist name stay as written. Discord needs at least two characters in a text line, so shorter lines are left off the card.

Other scripts can read what is playing from the mpv property `user-data/mpv-rich-presence/playing`, and where the panel and prompts are from `user-data/mpv-rich-presence/boxes`, in window pixels. To toggle the card with a key, add a line such as `D script-message-to rich_presence toggle` to `input.conf`. The same target also accepts `on`, `off`, `application_id <id>`, `folder_filter_mode <mode>`, `folder_list <paths>` and `pause_timeout <seconds>`.
