# Mac tuning page dependency

The deployed page uses the knobs commit in `knobs-revision.txt`, published on
`kitlangton/knobs` as `oc341-preset-perf`. It includes `onSetBatch` and preset
rendering fixes. Later knobs UI work is not part of this deployment.

`package.json` keeps the existing sibling-checkout development dependency. Before
building the page, build that exact knobs revision in a separate worktree and
point `scripts/tune-page/node_modules/knobs` at it. Do not move a shared or dirty
knobs checkout. `bun install` can replace the link: verify it afterward. Calling
`ln -s` over an existing directory creates a link *inside* it; move the installed
directory aside first.

For deployment, copy that build's `package.json` and `dist/` to an immutable,
revision-named dependency directory, link the page to it, and restart its
lightweight server. No knobs build is needed on the Pro. Keep
`~/.cache/opencode-tune/` and the server's captures directory intact.

First start an isolated tune server with a paired phone or native peer (for
example, `scripts/bench-tune-peer.ts` on a leased simulator via
`~/bin/mac-sim-lease`): `scripts/bench-tune-browser.ts` throws when no phone is
paired. Then set `BENCH_URL` to that reachable paired server and run
`scripts/bench-tune-browser.ts` via `hivemind run --kind browser` (see
`docs/tuning.md` and `docs/devbox.md`). Summarize the Chrome input tasks with
`python3 scripts/bench-tune-analyze.py <result-directory>`. A whole observation
window's task total includes the animations; it is not a single-frame latency.
