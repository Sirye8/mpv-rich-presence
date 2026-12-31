# Build from source

## Prerequisites

- CMake 3.21 or newer for the configure preset
- A C++20 compiler and standard library with `std::format` support
- vcpkg
- Python 3.9 or newer for packaging and account tests
- [Discord Social SDK](https://discord.com/developers/social-sdk)

## Build and package

1. Clone the repository with its submodules.

   ```bash
   git clone --recursive https://github.com/Sirye8/mpv-rich-presence.git
   cd mpv-rich-presence
   ```

2. Extract the Discord Social SDK for your platform into `thirdparty/discord_social_sdk`. CMake expects the headers in `include/`. On Windows it uses the import library in `lib/release/` and the DLL in `bin/release/`. On Linux it uses the shared library in `lib/release/`.

3. Bootstrap vcpkg.

   ```batch
   .\thirdparty\vcpkg\bootstrap-vcpkg.bat
   ```
   *(or `./thirdparty/vcpkg/bootstrap-vcpkg.sh` on Linux)*

4. Configure with CMake. For a Windows x64 package, add `-DVCPKG_TARGET_TRIPLET=x64-windows-static-md` to the configure command.

   ```bash
   cmake --preset default -DCMAKE_BUILD_TYPE=Release
   ```

5. Build the Release configuration and run the tests.

   ```bash
   cmake --build build --config Release
   ctest --test-dir build -C Release --output-on-failure
   ```

### Package contents

Run `python tools/package.py dist/mpv-rich-presence-windows-x64.zip` on Windows. On Linux, use `python3 tools/package.py dist/mpv-rich-presence-linux-x64.zip` and name the output for your architecture. Packaging runs on the target platform and supports Windows x64 and Linux x86-64 or ARM64.

The script builds Release, runs CTest and archives a clean install. It writes a SHA-256 checksum next to the ZIP. The archive's `build-info.json` records the version, source commit, platform and architecture. A copy installs with the plugin so **Diagnostics → Release** can show it. Each ZIP includes the plugin, the shipped config, runtime files and license notices. Chromaprint comes with its corresponding source and licenses. Windows x64 also includes embeddable Python. Linux uses system Python.

The [README](../README.md), [user guide](user-guide.md) and screenshots are published in the repository. The packaged config links to the settings guide.

The Windows x64 ZIP is the prebuilt release asset. Linux users can build the same tag using the steps above. The live panel blur requires an mpv build with the `gpu-next` output.

Compiled binaries will be generated in `build/Release/rich-presence.dll` (or `build/rich-presence.so`).

### Title lists

The build turns `data/*.json` and `data/words.txt` into `titles.sqlite3`, which ships next to the plugin. Run `python tools/update_titles.py` to refresh the anime, film and show names from Wikidata, then run the tests: a new title can change what a short name means. `data/words.txt` is kept by hand.

## Test the package in CI

The **package** job builds the Windows and Linux packages, checks the recorded Discord SDK calls and runs the packaged panel tests on pushes to `main` and on manual runs. Its steps live in `.github/actions/package`, which the release workflow uses too. It downloads a trimmed Discord Social SDK from the private repository `Sirye8/discord-social-sdk-ci` and checks it against the `DISCORD_SDK_ARCHIVE_SHA256` repository variable. The `DISCORD_SDK_TOKEN` secret must hold a fine-grained token with read-only access to that repository's contents. Pull requests and forks skip the job.

To replace the SDK, upload the new archive to the `sdk` release of that repository and update the variable with its SHA-256.

## Release a version

Every release, including one that only fixes bugs, increases the second version number: `v3.0`, then `v3.1`. A major version is for a rebuild such as v3.0.

1. Update `project(... VERSION 2.10)` in `CMakeLists.txt`, `"version": "2.10.0"` in `vcpkg.json` and any version lines in the docs. Commit only these changes as `chore(release): set version to 2.10`.
2. Add the release text as `docs/release-notes/v2.10.md`, with **What's new**, **What's fixed** and **Upgrade**, and a link to that version's section of the [changelog](changelog.md).
3. Push `main` and wait for the Regressions workflow to pass.
4. Tag the release commit and push the tag: `git tag v2.10` then `git push origin v2.10`. The **Release** workflow builds and tests both packages, checks their `.sha256` files and creates the release titled `v2.10` with `mpv-rich-presence-windows-x64.zip`, `mpv-rich-presence-linux-x64.zip` and both checksums. Running it again for the same tag replaces the files.

To release by hand, run `python tools/package.py dist/<name>.zip` on each platform, then `gh release create v2.10 -R Sirye8/mpv-rich-presence --verify-tag --title v2.10 --notes-file docs/release-notes/v2.10.md` with the ZIPs and `.sha256` files. Keep `-R`: a clone that also has the original project as its `upstream` remote can make `gh` target that project instead.

## License

See [LICENSE](../LICENSE) for the project's license and [NOTICE](../NOTICE) for upstream attribution and third-party terms.
