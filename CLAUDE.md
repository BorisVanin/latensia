# Working on Latensia

What the app does, and how to set it up, build and use it: [README.md](README.md).

## Changes reach `main` only through pull requests

1. Start a new branch from an up-to-date `main`, named after the task (`first-slice-decoding`, `report-columns`).
2. Make the changes and commit them on that branch.
3. Push the branch and open a pull request with `gh pr create`.
4. The maintainer reviews it and squash-merges it. Don't merge it yourself.

The squash commit on `main` takes the pull request's title and description, so write both for someone
using the app: what changes for them, not which files were edited. The same goes for commit messages.
No `Co-Authored-By` or other attribution lines.

## Version and build number

Both are in `Version.xcconfig` and nowhere else.

- Raise the build number (`CURRENT_PROJECT_VERSION`) by one with every change to the app's code. Two
  different builds must never carry the same number.
- Change the version (`MARKETING_VERSION`) only when asked.

## Private data

An RTSP URL can contain a password: never write it to a file, log, report or commit. Personal settings
belong in `.envrc`, which git ignores.

## Releases

Read by the `release` skill.

- Release command: `make dmg`, run in the project folder. It writes `dist/Latensia-<version>-<build>.dmg`.
- Version: `MARKETING_VERSION` (three parts) and build number `CURRENT_PROJECT_VERSION`, both in `Version.xcconfig`.
- The skill may run `make dmg` on this Mac itself: signing and notarization use the maintainer's keychain.
- Tag `v<version>`, one release per version. The build number stays out of the tag.
