# Fork notes

Self-use build of upstream [Shahfarzane/appshots](https://github.com/Shahfarzane/appshots).

- `perf/app-icon-single-rep`: the fix, offered upstream as a PR.
- `fork/build`: that fix plus this file and `.github/workflows/fork-build.yml`. Every push builds
  `Appshots.app` on a GitHub macOS runner (local Xcode not needed) and uploads it as an artifact.
- `feat/single-paste`: pushes also run Fork build (tests + app artifact only).

## Install a build

```sh
gh run download -R Dongmayyys/appshots -n Appshots-<sha> -D /tmp/appshots-build
ditto -x -k /tmp/appshots-build/Appshots.zip /tmp/appshots-build
codesign --force --sign - --identifier ceo.nerd.appshots.cli \
  -r='designated => identifier "ceo.nerd.appshots.cli"' \
  /tmp/appshots-build/Appshots.app/Contents/Helpers/appshotsctl
codesign --force --sign - -r='designated => identifier "ceo.nerd.appshots"' \
  /tmp/appshots-build/Appshots.app
```

Quit Appshots, move the old `/Applications/Appshots.app` to the Trash, copy the new one in, launch
it. The designated requirement pins the TCC identity to the bundle id, so Accessibility and Screen
Recording survive rebuilds; the first install over the official Developer ID build needs them
granted once more.

## Updates

The build points Sparkle at this fork's (nonexistent) release feed, and `~/.appshots/config.json`
has `autoUpdate: false`, so upstream releases never overwrite it. To take an upstream release:
rebase both branches on `upstream/main`, push `fork/build`, install the new artifact.
