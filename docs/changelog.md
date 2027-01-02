# Changelog

Every change, version by version. The [release notes](https://github.com/Sirye8/mpv-rich-presence/releases) only cover the highlights. Releases before v2.10 are described on their release pages.

## Unreleased

- **Updates from the panel.** Once a day mpv looks for a newer release on GitHub and offers to install it. The new **Updates** page has **Check now**, a switch for the daily check, and **Install updates by itself**, which is off by default. Downloads are compared with the release's checksum and installed after mpv closes. Settings, history and accounts aren't touched, and the old version is put back if something goes wrong. See [Update from the panel](user-guide.md#update-from-the-panel).
- **Get mpv-aura-osd** on the same page installs it after you confirm. It only shows while you don't have it.
- Works together with [mpv-aura-osd](https://github.com/Sirye8/mpv-aura-osd) when both run. The panel and prompts look like its menus, down to the glass, corners, text size and motion, and mpv-aura-osd shows the title and cover found here. Its look options are on the **Panel look** page too, and a change in either place counts for both. **Follow mpv-aura-osd's look** under **Panel look** turns the first part off. It only shows while mpv-aura-osd runs. See [Together with mpv-aura-osd](user-guide.md#together-with-mpv-aura-osd).
- Private sessions and hidden or excluded files stay private from mpv-aura-osd too. The other way around, a file you make private in mpv-aura-osd isn't shared, looked up, tracked or scrobbled here.
- **A new look morphs in.** Change a theme, color, glass, corner, font, density or size, and the open panel and prompts turn into the new look instead of switching to it. It also works for several changes at once, for a change while the last one is still moving, and for changes made in mpv-aura-osd.
- The glass stays when the next file starts while the panel is open. Profiles in `mpv.conf` that choose other shaders per video size took it away.
- The message after turning the card on or off with a key shows in mpv-aura-osd's style while it runs.
- New text boxes, for the searches and everywhere else you type. Letters rise into place, deleted text fades out, and the cursor glides along. They can be used with the mouse too, and take the usual keys for moving and erasing by word, copying and cutting. Long text scrolls along with the cursor.
- The panel moves at the refresh rate of your screen too when you open it right after mpv starts. Before, it could stay at the rate of the video until you opened it again.
- The panel, prompts and messages move more evenly while a video plays, and take less from it. When repeating every frame at the refresh rate of your screen is too much, mpv draws them between two video frames instead. Scenes full of signs used to lose most of their frames while the panel was open. Videos with 50 or 60 frames a second get a smoother panel too. When your computer was only busy for a moment, the panel goes back to the full rate by itself.
- The glass follows the video without a delay, in the panel, prompts, messages and tooltips.
- The first tooltip, message or dialog after mpv starts no longer holds the video up for a moment, and neither does the first use of the glass.
- The panel keeps its content visible while it changes size during a search. Before, it blinked.
- Screenshots saved while the panel is open no longer have a blurred box in them. **Ctrl+s**, which saves the window as you see it, still includes the panel.
- Subtitles and signs behind the panel are blurred along with the video. Before, they showed through sharply and made the panel hard to read. The shadow and the glass stay steady while signs come and go. This needs mpv 0.40 or newer. Older versions get a darker panel while subtitles are on.
- With a busy processor the panel stutters less. Windows gives mpv a slightly higher priority while the panel, a prompt or a message is open.
- **Set video shaders aside** under **Panel look**, off by default. Heavy video shaders keep the panel below the refresh rate of your screen, for example on 4K video. With this on they pause while the panel is open, and the video can look slightly softer until it closes.
- Every small button lights up under the pointer, including the one that empties a search.
- On the home page, the buttons below the current file no longer touch it when it is selected.
- The **Sharing** button on the home page shows when the card was turned off with a key or in the configuration file, and turns it on again.
- Tooltips no longer cover the drawn Discord card. They go below or above it.
- The drawn Discord card also shows when there is no room beside the panel, below the rows. **Card preview size** under **Panel look** makes it smaller or larger.
- **Retry when AniList is busy** on the **Anime lists** page, off by default. An edit that AniList refuses because of its request limit is sent again after the wait it asks for, up to two more times.
- With no file open, or in a song without a cover, the panel is less transparent, because mpv can't blur anything behind it then.

## v3.1

### Panel

- The panel, prompts and messages move at the refresh rate of your screen while a video plays. Before, mpv drew them only with a new video frame, which is 24 times a second for most films. While one of them is open, mpv now repeats each video frame to match the screen, whatever its rate, and stops shortly after the last one closes. The video keeps its speed and stays in sync, and hardware decoding stays on. If the computer can't keep up, or the video falls behind its sound, the rate is lowered.
- The wheel, touchpad and scrollbar move the page smoothly instead of jumping from row to row. The same goes for dropdowns and long tooltips.
- Pages with many covers scroll smoothly. Covers just outside the view are loaded before you reach them.
- The panel opens faster, above all the first time after mpv starts. mpv used to load every font in your `fonts` folder again on each opening, and the panel waited for the video many times before it could move.
- The blur moves, grows and fades together with the panel. Before, the blurred area could show by itself for a moment before the panel appeared and after it closed. What is inside the panel is now cut off at its edge while it grows.
- After a short wait, an animation goes on from where it was instead of skipping ahead.

## v3.0

### New

- **Not-sure prompt.** When two titles fit a file almost equally well, mpv keeps its best guess and shows the closest titles with cover, year, rating and how well they fit. Pick one, open **More**, search by hand as anime, film, TV show or music, or choose **Never this file** or **Never this series**. It never takes the keyboard, closes after 30 seconds, and list updates wait while it's open. **Not-sure prompt** has its settings, including how often it asks. See [When mpv is not sure](user-guide.md#when-mpv-is-not-sure).
- **Pick the title** on the home page, or **Alt+i** (`pick_key`), opens the same list for any file.
- **Saved choices.** Answers are tied to the folder and the series name together, so other files in the same folder aren't touched. The page lists them, and each can be changed or forgotten. They are part of the settings export.
- **Why this match?** shows the titles that were compared and what spoke for and against each.
- **Personal videos.** Phone, camera and screen recordings are recognized by name, tags and length, and left alone. mpv can also ask about them or treat them like any file, and you can list your own folders.

### Recognition

- Rewritten in C++ and run on one background thread. Python is no longer involved.
- Anime, films and shows are searched side by side and scored on name, year, length, season, episode and popularity. Before, the first service with an answer won.
- Names with one or two wrong letters, missing or extra spaces, other spellings and symbols such as `:` or `-` are found. Lists of 7,400 anime, 29,000 films and 15,400 shows ship as a small database, and Kitsu helps with the spelling of anime.
- Anime films, OVAs, specials, recaps and `.5` episodes go to their own AniList entry if there is one. If not, they are shown under the series and never counted by themselves.
- Songs with typos in their tags or file name are found on MusicBrainz.
- Two unrelated titles with the same name are no longer guessed between. mpv asks.
- **Movies & TV** compares both. Before, it tried movies first.

### Panel

- Opens on a home page with search, the current file, quick switches and the sections. The pencil lets you move, hide and resize its parts. The list of sections on the left is gone.
- Settings are saved right away, with **Undo** or Ctrl+Z for the last 40 changes. **Apply** and **Cancel** are gone from **Appearance**.
- New themes **Frosted glass** (the default) and **Light glass**, and an option to follow Windows' light and dark mode. The accent can come from the cover, the theme, Windows or your own color.
- Drag, resize and zoom the panel. Its place is remembered for every window size unless you turn that off. Position, size and home page can be locked, one by one or together.
- Messages, the ask prompt and the not-sure prompt share one pill at the top center. **Prompts appear** brings back separate corners, where prompts on the same side now take turns.
- Springy motion by default, with **Calm** and **Off**, three speeds, and buttons that rise under the pointer. **Density → Compact** fits more on screen.
- Tooltips and dropdowns match the new look, and short choices are tiles in the row.
- The panel redraws only the parts that change.

### Performance

- One mpv window with a video needs 83 MB, down from 113 MB. mpv alone takes 42 MB. Three windows need 249 MB, down from 332 MB, and use 3 processes instead of 9.
- Title lists are read from disk when a file needs them and let go after three minutes.
- Covers and avatars are loaded inside the plugin.

### Fixed

- Watched anime films are offered to your list. A film counts as one episode, and the prompts say film.
- An anime picked by hand is tracked like one that was found automatically.
- File names with invalid characters no longer cause errors.
- The first page of the panel says **Anime lists** instead of AniList.
- **High contrast** gets the stronger outlines it was meant to have.
- The MyAnimeList sign-in can't share its port with another program anymore.
- Searching and typing in the panel work without a video window on mpv older than 0.38, such as the one in Ubuntu 24.04.

### Under the hood

- The C++ and Python versions of the recognition found the same match for all 13,765 test files both could be compared on.
- New records keep v2.11 working after a downgrade. A v3.0 settings export can be read by v2.11, without the saved choices.
- The shared TMDB service also returns ratings, vote counts and other names. File names and paths are still never sent.
- `tools/update_titles.py` refreshes the title lists from Wikidata.

## v2.11

### New

- **Tracking list.** Choose AniList, MyAnimeList or Both on the **Anime lists** page. MyAnimeList now works without an AniList account: anime is still matched through AniList's public catalog, and watch time, Ask, Automatic, pending updates, stepping, dates and rewatches go to MyAnimeList. If you had both connected in v2.10, you start on Both. See [Track on MyAnimeList](user-guide.md#track-on-myanimelist).
- **My list.** Browse everything on your list from the **Anime lists** page, as rows or as a grid of covers. Filter by status, sort by last update, title or score, and search by any of an anime's titles. See [Browse and edit your list](user-guide.md#browse-and-edit-your-list).
- **List entry editor.** Change the status, episodes, score, rewatches, start and finish dates, notes, **Private**, **Hide from status lists** and **Favourite** of any anime on your list, and MyAnimeList's **Priority** and **Tags**. It doesn't have to be playing. The entry is read again before anything is sent, and nothing is sent if it changed in the meantime.
- **+1.** One click records the next episode, on **Now playing**, **Anime lists** and every row of **My list**.
- **Undo last change.** Puts back what each list had before the last change, including recorded episodes and removed entries. Custom lists and advanced scores of a removed entry don't come back.
- **Add and remove.** Add the matched anime to your list with a starting status, or remove it from one list or both.
- **Scores in your own format.** The panel reads the scoring system of your AniList account. **Score format** can override it. The score is a slider in steps of 1 for 100 points, and you can type a score instead. MyAnimeList gets it converted to 1 to 10.
- **When the lists disagree.** With both lists, the page shows different episode counts, statuses and scores next to each other, with a choice of which values to keep. You can also let AniList or MyAnimeList always win, which never lowers progress.
- **MyAnimeList links.** **Enter ID or link** accepts a MyAnimeList link or `mal:` ID, and **My MyAnimeList profile** is a new button for the Discord card.
- If one site is down, the other still gets the update. The missed one is sent later or offered again.

### Panel

- The **AniList** page is now called **Anime lists**, since it covers both sites. Sign-in moved to its own **Accounts** page.
- With MyAnimeList as the only list, the page's rows, its help and the prompts say MyAnimeList and use its status names, such as Plan to watch and On hold.
- **Diagnostics** shows which list is tracked and whether each account is connected.
- **Status on Apply**, **Apply progress** and the separate 1 to 10 score row are replaced by the entry editor. **Now playing** shows the anime with its cover and a **+1** button.
- Arrows, checks, plus, minus and close signs are now drawn icons instead of text characters, so they look the same with every font. A change such as episode 4 to 5 shows the new value in a pill.
- Episode counts read "4 of 26" with a progress bar instead of "4 / 26".
- The ask prompt uses the colors from **Panel look**. It always had the default ones before, even with **High contrast** on.
- **Apply** on the **Appearance** page is only the button at the bottom, no longer a row as well. The keyboard still reaches it below the last row.
- Text is measured more closely, so status dots sit next to their text and long titles are cut later.
- Panel images no longer stay on screen after closing the panel with animations off.

### Fixed

- MyAnimeList sign-ins are renewed halfway through their lifetime. Before, only the last hour counted, so anyone who didn't open mpv in that hour had to sign in again.
- Two mpv windows renewing the MyAnimeList sign-in at the same time no longer sign each other out.
- An update that MyAnimeList refuses stays in the queue with the reason and no longer blocks the ones behind it.
- When MyAnimeList asks to slow down, every mpv window waits.
- When the two sites count a season's episodes differently, each keeps to its own count.
- Clearing **Waiting MyAnimeList updates** or the update settings in **Saved data** works. It showed an error before.
- A refused sign-in form no longer shows a connection error on Windows.

### Security

- MyAnimeList requests refuse redirects, so the sign-in token can't be sent to another address.

### Under the hood

- AniList and MyAnimeList sit behind one interface, with conversions in one tested module.
- Records of MyAnimeList-only tracking use their own keys, which v2.10 ignores and keeps. The downgrade test covers them.

## v2.10

### New

- **MyAnimeList sync.** Connect a MyAnimeList account on the AniList page, and every AniList update the plugin confirms is copied there too: the episode count, the status and, if you want them, the start and finish dates. Progress on MyAnimeList is never lowered, except when a rewatch starts. Updates that can't be sent wait in saved data, are retried every few minutes and survive restarts and expired sign-ins. Sign-in uses PKCE on `http://localhost:47654/callback`, so no secret ships with the plugin. Nothing changes until you connect. See [Track on MyAnimeList](user-guide.md#track-on-myanimelist).
- **AniList start and finish dates.** With **Fill in start and finish dates** on, the first recorded episode sets the start date and completion sets the finish date, only where AniList has none. Off by default.
- **A score on completion.** **Ask for a score when completed** adds a reminder when an anime is completed without a score, and completed entries get a **Score** choice from 1 to 10. AniList shows it in your account's own score format. Off by default.
- **WAL journaling for saved data.** One mpv window can now read the database while another writes, which removes most "database busy" waits. The database is switched the first time it's opened and every row is kept. Versions from v2.0 on still open it, so going back to an older release works.
- **One AniList rate-limit wait for all windows.** When AniList answers with "too many requests", every open mpv window waits, not only the one that was refused. Requests are also spaced out when AniList's headers say only a few are left for the minute.
- **Linux release package.** Releases now include `mpv-rich-presence-linux-x64.zip` next to the Windows ZIP, both built and tested by a workflow that runs on every version tag.

### Panel

- Rows look like what they do. Only rows that open a page get a chevron, dropdowns get a down arrow, links an outward arrow, and actions a tinted fill. Read-only values have no fill. The icons are drawn as shapes, so they look the same with any font.
- Keyboard focus is an accent outline instead of a side bar. The keyboard skips labels and read-only rows, scrolls past the last usable row, and shows a row's help after a short pause.
- Left and Backspace go back, or to the section list on a wide panel. Tab moves between the section list and the page. Escape closes the panel from a section's first page. Pages open on their first usable row, so **Confirm** is focused on a confirmation.
- Status rows on **Privacy & windows** and **Diagnostics** show a green, amber or red dot. Long pages are split into labelled groups such as **Status** and **Saved settings**.
- Plainer wording: **Discord connection: Connected**, **Settings: Loaded**, **Recognition set by: This folder**. The Discord sharing choice reads **Full card**, **Generic card** or **Hidden**.
- The ask prompt keeps the arrow keys for seeking until you press Tab.
- The panel can grow to 80% of the window height, follows `display-hidpi-scale` when `osd-scale-by-window` is off, and uses `osd-font` (Segoe UI on Windows with the default font).
- Toasts appear at the top right. The background blur stays behind the panel until it has faded out.
- The blur takes 32 samples on a spiral instead of 9 on a grid, so strong blur no longer shows ghost copies of the video.
- The panel edge takes its color from the theme, so light custom themes no longer get a dark grey border.
- Changing the accent, opacity or blur of a customized High contrast theme is saved again.
- Pressing the menu key with unapplied card edits asks to apply, discard or keep editing instead of dropping them.
- Focus stays on the picked search result when several results share a title.
- The main action, such as **Update AniList** in the ask prompt, shows its keyboard focus outline outside its fill, where it can be seen.
- **Save for → Folder** stops counting after 1,000 files or 300 folders, so a large library or network share can't freeze mpv.

### Fixed

- Titles are compared with apostrophes removed, so release names like `The Devils Hour` match `The Devil's Hour`. Titles are still compared in the v2.9 form too, so saved TV folder rules keep working. Thanks to @sKiZmm for [pull request 3](https://github.com/Sirye8/mpv-rich-presence/pull/3).
- Titles containing `:`, `/`, `&`, `#` or `?`, such as Re:Zero, Fate/Zero, Marley & Me and #Alive, are searched instead of being refused.
- Anime file names with emoji or rare CJK characters keep those characters on Windows.
- **Refresh match** works for shows matched through a TV folder rule.
- Nothing is shared until every saved privacy rule for a new file has been read. Before, a busy database could leave the previous file's rules in place.
- If another window held the database while mpv started, the plugin now keeps trying to open it instead of sharing nothing for the rest of the session.
- File names that aren't valid UTF-8 on Linux no longer stop the plugin.
- The Discord SDK loads from a temp folder with non-ASCII characters in its path.
- Two windows updating AniList take turns for up to two minutes. If the other window takes longer, the message says which window and which service it's updating.
- Pending AniList updates and queued Last.fm scrobbles are kept when the same user signs in again.
- Queued scrobbles stay in the queue until Last.fm answers, so closing mpv mid-send loses nothing.
- Tracks Last.fm has no page for are still scrobbled.
- A custom scrobble point can't count a play earlier than Last.fm's minimum.
- Closing a window removes all of its rows from saved data.
- `rich-presence.conf` lines that are missing fall back to the bundled defaults.
- The panel shows the TMDB key the helper actually uses.
- A declined AniList sign-in reports the error at once instead of waiting three minutes.
- Songs match and get album art when MusicBrainz or the Cover Art Archive is slow to connect. Lookups wait up to 10 seconds instead of 4, and covers up to 20.

### Security

- The sign-in steps of the public AniList service are rate limited per address.
- Imported settings keep pinned image links only when they are plain `https` links.
- The TMDB poster path is checked like the still path.
- Panel images on Linux use private temp files instead of predictable names in `/tmp`.
- Two drawing paths now escape text, so a brace in a title can't change how the panel is drawn.

### Performance

- The folder filter resolves the playing file's path once per file instead of on every check.
- The ask prompt checks for a pending prompt once a second instead of four times.
- The TMDB relay keeps movie, show and episode details in Cloudflare's cache for a day. Searches are never cached.

### Under the hood

- The old implicit AniList sign-in path, unused code and unused state fields are removed.
- Lease file handling and the recognition entry point are split into smaller pieces. Recognition replay output is unchanged.
- Privacy tests call the real privacy gate instead of copies of it.
- A downgrade test runs v2.9 and this release against the same database in turn.
- CI and the release build share one package action and run the recorded Discord SDK call test.
