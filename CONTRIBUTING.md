# Contributing

Bug reports are welcome. Pull requests are welcome for fixes.

- Build with `./gradlew build` (macOS, Apple Silicon, Java 25, Xcode command line tools). The build fails if the current version has no `CHANGELOG.md` entry.
- Run the headless tests with `python3 tools/test_terrain_lod.py` after building. CI runs them too, leaving out the timing-based fluid cost test.
- Keep changes focused and match the surrounding code style.
- Do not commit personal paths, user names, logs or world data. `./gradlew checkPrivacy` checks tracked text and processed resources for personal paths and the local user name; it does not generally detect logs or world data. Run `git config core.hooksPath .githooks` once so `.githooks/pre-push` also checks your commits before they leave your machine.
- By contributing you agree that your work is licensed under Apache 2.0.

## Pull requests

Use the [PR template](.github/pull_request_template.md). For releases, title the PR `Pure Metal <version>`. For other changes, use a short title like `Fix bright streaks on signs`.

- Open with one sentence about what changes for players. For a release, use up to three short bullets covering the main changes. Leave the full list in the changelog.
- Under **Tested on**, give the Minecraft version, loaders and what you checked in one line. Mention an important gap if there is one. If you only built the jars, say so.
- End with `Fixes #123` on its own line for each issue the PR closes. Omit this when there are none.

Example

> Fixed bright streaks across signs when moving the camera.
>
> **Tested on**
> Minecraft 26.4.1 with Fabric. Checked signs while walking past them.

## Changelog and release notes

Use `## Unreleased` until the release entry gets its `## <version>` heading. Use bold section titles followed by bullets. Keep this order and skip empty sections.

**Shaders**, **Performance**, **Terrain LOD**, **Settings**, **Distant Horizons**, **Fixes**, **Translations**, **Miscellaneous**

- Keep every nonempty changelog section in release notes unless explicitly asked to omit it. Use **Miscellaneous** for brief notes on cleanup and testing.
- Start new features with “Added” and fixes with “Fixed”. For improvements, state the visible effect. Combine related changes in one bullet of one or two sentences.
- For shaders, name what players see and when it happens. Use the exact menu label if a setting matters. For example, “Fixed distant water losing its waves and reflections with LOD transparency off.”
- Link issues and PRs inline, for example `([#37](https://github.com/imCinq/pure-metal/issues/37))`. Credit outside contributors with `by [@handle](url)`. A feature release can open with a gallery image.

For both formats, use plain words. Leave out renderer internals, commit details, personal names, tool credits and em dashes. Only claim what was verified. Use “about” for measured performance figures.
