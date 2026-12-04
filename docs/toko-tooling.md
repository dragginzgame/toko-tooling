# toko-tooling

The source distribution of Toko Studios development tooling: scripts,
Make interfaces, CI actions, catalogs, rules, licenses and guides. Its empty
Rust library is dependency-free and `no_std`, with no build script.

The package's authoritative licence is provided in `LICENSE.md`. See
[the licensing guide](https://github.com/dragginzgame/toko-tooling/blob/main/docs/licenses.md).

For a Rust workspace, select an exact reviewed release in
`[workspace.dependencies]`. Each maintained package inherits it as a
dev-dependency. For first installation, resolve the new dependency with
`cargo metadata --format-version 1`, then bootstrap from a reviewed checkout or
authenticated crate archive. The [adoption guide](https://github.com/dragginzgame/toko-tooling/blob/v0.47.7/docs/adoption/consuming-snapshots.md#start-here)
gives the manifest entries, installer arguments and verification steps.

To update an installed workspace, edit the pin, run
`cargo update -p toko-tooling`, then run `make toko-tooling-preview`,
`make toko-tooling-update` and `make toko-tooling-check`. Update each
independent workspace lock that selects the package.
