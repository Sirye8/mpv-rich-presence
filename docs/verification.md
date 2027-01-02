# Implementation and verification

The in-player interface and tracking build on [`v1.0.10`](https://github.com/Sirye8/mpv-rich-presence/tree/v1.0.10). Use these checks when testing a build or preparing a release.

## Implemented areas

| Guide area | Implementation |
| --- | --- |
| Player panel | A home page with search and tiles that can be rearranged, nine sections, changes saved at once with Undo, six themes, an accent from the cover, springs, dragging, resizing, zoom and locks, one pill or separate corners for prompts, and a drawn Discord card preview. |
| AniList account | Public authorization-code exchange, browser profile confirmation, OS credential storage or session-only login, a profile link and avatar in the panel, progress editing, conflict checks, reconnect and disconnect. Disconnect can separately forget the current account's local history. |
| List entries | One editor for AniList and MyAnimeList: status, progress, score in five formats, rewatches, dates, notes and each site's own fields, for the matched anime or any other on the list. The whole list as rows or covers, one-click episodes and undo of the last change. Tracking on either list or both, with disagreements shown side by side. |
| Watch tracking | Monotonic elapsed time, independent sampling during network requests, shared ownership across processes, Ask/Automatic policies, gap review, skips, pending proposals, Review now without playback, one-episode steps with Cancel, rate-limit waits and explicit rewatch cycles. |
| Last.fm | Browser sign-in, scrobble point and real-listening rules, Now Playing updates, Love, an offline queue with original timestamps, and recent scrobble history. |
| Recognition | Native scoring of anime, films, shows and songs on one background thread, shipped title lists, Kitsu for spelling, TMDB with Wikidata and TVmaze as fallback, the not-sure prompt, saved choices, personal videos, folder rules, manual corrections and optional AcoustID. Requests are cached and shared by all windows. |
| Appearance | Original SDK-call fixtures, optional presets, templates, language and numbering controls, per-media layouts, artwork, timers, buttons and supported links. |
| Local data | SQLite records by category and scope, individual match-field removal, account-scoped clears, cancellation of stale work and privacy protection after removing restrictions. |

## Repeatable checks

- The account and tracking regressions cover settings transfers through a v2.0.0 database, hidden tracking preferences, provider match metadata, per-cycle retention, final-episode completion cleanup, and the all-account watch reset. The panel checks verify that dropdowns keep surrounding settings in place and support keyboard, pointer, scroll, and hover-away dismissal.

- `ctest --test-dir build -C Release --output-on-failure`: native regressions, account/tracking tests, Last.fm scrobbling tests, the automatic recognition replay and Original SDK-call fixtures. Account tests cover two-process credit/write deduplication, stale responses, scoped deletion, disconnect races, sampling during a blocked account operation, pending-update review and stepped progress.
- `MPVRP_MODULES=<repo>/script-modules/mpv-rich-presence mpv --no-config --load-scripts=no --idle=yes --vo=null --ao=null --script=tests/sheet_tests.lua`: the panel renderer and menu model, including dropdowns, tooltips, prompts, the card preview and its images. `tests/motion_tests.lua` runs the same way and checks the springs and the change from one look to another, `tests/pace_tests.lua` what draws the panel between two video frames, `tests/link_tests.lua` the link with mpv-aura-osd, and `tests/live_tests.lua` plays short clips to check that subtitles can go behind the panel without stopping the video. Exit code 0 means every check passed.
- `python -B tests/sites_tests.py` and `python -B tests/listsync_tests.py`: tracking and editing on AniList, MyAnimeList and both against stand-ins for the two sites, the whole list, undo, and the score, status, date and episode conversions between them.
- `python -B tests/updates_tests.py`: updates against stand-ins for the downloads. It covers checksums, unsafe names, incomplete packages, an open window, a failure or a stop halfway, the daily check, and the first install of mpv-aura-osd. Every file outside the program must stay the same.
- `node --test tests/cloudflare.test.mjs`: encrypted ticket handoff, verifier checks, expiry, the registered public callback, credential isolation and route restrictions for the TMDB relay, and its one-day detail cache.
- `python -B tests/downgrade_tests.py <new-package> <older-package> <mpv-executable>`: the older release creates data, the new build opens it and adds its own records, the older release reads and saves it again (also while a new window has it open), and the new build loads it once more. Every row must survive.
- The account tests also cover MyAnimeList sync: the PKCE sign-in on the loopback port, never lowering progress, the offline queue and an expired sign-in. They cover AniList start and finish dates, the score and the shared rate-limit wait too.
- `python -B tests/package_tests.py <extracted-package> <mpv-executable>` checks the installed Lua modules, including panel navigation, tooltips, animations, OSC margins and settings persistence. Check that the binary ZIP includes the shipped config and license files. The documentation and screenshots live in the repository.
- GitHub Actions runs a source replay and panel checks on Linux. For the Windows and Linux clean ZIP jobs, set the repository variables `DISCORD_SDK_ARCHIVE_URL` and `DISCORD_SDK_ARCHIVE_SHA256` to an authorized SDK archive containing the required platform files and its checksum. Keep live browser sign-in, physical touchpad behavior, and the second-account Discord card check on the pre-release checklist.
- `tests/panel_smoke.lua`: captures seven panel sections (all but Last.fm) from an isolated mpv install. Allow each page to reach the video output before taking its screenshot.
- `python -B tests/live_signin.py <installed-package> <mpv-executable>`: interactive, read-only public sign-in. It verifies Viewer, checks session-only storage, closes mpv and deletes the disposable config. It never edits the list.
- `python -B tests/live_anime_match.py <package-or-install> <mpv-executable> <ffmpeg-executable>`: verify that the season-two filename resolves to Youjo Senki II episode 8 and an AniList outage keeps movie and TV fallback disabled. The test generates its own footage and disables Discord sharing.
- `python -B tests/live_ask_prompt.py <package.zip> <mpv-executable> <ffmpeg-executable>`: exercise timed and untimed reviews, quit, window close, Next, and natural playlist advance with a saved local proposal. Add `--capture <file.jpg>` to check the graphical EOF prompt and capture it in mpv.
- Add `--uosc <uosc-script-directory>` to the Ask check to exercise Next and Previous through a local uosc install, including review at natural EOF after returning to an episode.

### Automatic recognition replay

The `automatic-recognition` CTest uses the same recognition code as mpv. Provider responses are controlled fixtures. It covers the Black Clover 170/171 boundary, explicit and absolute episode numbers, named cours, fractional and multi-episode files, alternate TV titles, movies, music, and offline fallback.

To replay a private inventory, prepare cases from an audit CSV and its provider journals, then pass them to the runner. The optional catalog JSON maps exact AniList search strings to their saved media rows. Keep inventory and result files under the ignored build directory.

```powershell
python -B tests/make_recognition_inventory.py build/recognition-audit/file-results.csv build/library-audit-v2 build/recognition-audit/inventory-suite.jsonl
python -B tests/recognition_suite.py build/Release/recognition-replay.exe --cases build/recognition-audit/inventory-suite.jsonl --output build/recognition-audit/inventory-results.csv
```

The CSV includes the expected result, evidence, actual match, and provider queries for each row. Rows without a reference result are marked unverified. Use the packaged live checks to verify provider availability and what mpv publishes.

The v2.0.0 replay covered all 4,761 rows in the local inventory. All 2,766 rows with reference results matched, and 1,995 rows lacked enough evidence for a verdict.

The public sign-in check passed on Windows on 6 November 2026. Windows and Linux builds, regression suites and packaged menu checks have passed. Captures have been inspected over bright footage in wide and narrow windows. Tests use disposable data rather than the user's installed mpv configuration.

On 11 November 2026, the extracted Windows ZIP matched Interstellar and Severance S01E02 through the shared TMDB service, Sousou no Frieren through AniList, and a tagged Bohemian Rhapsody fixture through MusicBrainz. The test used the bundled Python with the system interpreter off PATH and Discord sharing disabled. A 720p capture showed the compact panel and its hover help above the visible OSC.

On 29 November 2026, the v2.8 Windows build was checked from a second Discord account. Anime, movie, TV and music cards showed their artwork, progress and buttons, including a **My AniList** profile button. Those captures are the Discord screenshots in the README.

On 24 December 2026, v2.11 was checked on Windows with a real AniList account and a real MyAnimeList account, with **Tracking list** on **Both**. One anime that was on neither list was added, edited, completed, set to rewatching and removed again. Undo was tried on edits, on completing it and on removing it. Both sites were read back after the changes, and at the end both lists matched the copies made before the check. The check found three undo bugs, fixed before the release: dates AniList fills in by itself, notes with special characters on MyAnimeList, and changes cut short by a request limit. Private, hidden, favourite, priority and tags were only tested against stand-ins for the two sites.

On 31 December 2026, the v3.0 Windows build was checked in real mpv windows. Of 14,271 test files, 13,765 could be compared with the Python reference, and all of them got the same match. How often the prompt asks was changed on purpose. An upgrade from v2.11, a return to it and a settings transfer in both directions kept every row. It also played files with broken names, and three windows at once. The recordings with Android and Apple tags were made for the test. Real phone videos have not been tried.

On 1 January 2027, updating was tried on Windows with a made-up release on a local server. It ran with the bundled Python and two open mpv windows. The files changed only after the second window closed, including the plugin and the Python that was running. Linux has only the automatic tests so far.

## Remaining release checks

- Check the visible Discord card from a second account on Linux. Exact SDK-call parity is tested; Discord's current rendering, hover text and compact status still require that external check.
- Send a stepped AniList update on a real account and confirm each episode appears in the AniList activity feed.
- Complete the manual visual matrix for dark footage, high DPI, fullscreen transitions, long multilingual titles and every nested control. Existing captures and layout tests cover part of this matrix.
- Check album selection for untagged recordings with multiple AcoustID matches on Linux and Windows.
