# Local fleet dependency reports

From Toko Tooling, run `make stack-graph` with the [catalogued checkouts](stack-catalog.json) available under the same parent. Set `STACK_PARENT` for a different checkout directory. Run `make check-stack-graph` to compare the output against the current local manifests.

Open `target/stack-graph/docs/fleet/overview.md` for the compact application graph or `target/stack-graph/docs/fleet/stack.md` for package edges, release groups and declaration evidence. Arrows run from consumer to dependency. The compact graph follows unconditional normal dependencies through omitted helpers. The full graph labels development, build, conditional, native and qualification edges.

The generator reads local Cargo and npm manifests, including uncommitted changes. Use the affected workspace lockfile and target features for resolved versions. A missing checkout or invalid group prevents refresh. Use reports only after a successful generation or freshness check.

For a daily local refresh, install the [user service](../../tasks/systemd/toko-tooling-stack-graph.service) and [timer](../../tasks/systemd/toko-tooling-stack-graph.timer) in `~/.config/systemd/user/`. Set absolute `TOKO_TOOLING_ROOT`, `STACK_PROJECTS_ROOT` and a prepared Cargo `PATH` in `~/.config/toko-tooling/stack-graph.env`. Run `systemctl --user daemon-reload` and `systemctl --user enable --now toko-tooling-stack-graph.timer`. Inspect the latest run with `journalctl --user -u toko-tooling-stack-graph.service`.
