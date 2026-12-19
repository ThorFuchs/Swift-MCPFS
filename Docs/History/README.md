# History

Swift-MCPFS started in `ThorFuchs/Swift-MCP-SDK` under `Experimental/` and was
imported here with its history for 1.0. This folder keeps the records of that
campaign. They describe earlier states of the code and are not documentation
for the current release; use the [repository README](../../README.md) and the
DocC catalogs for that.

- [PROVENANCE-commit-map.txt](PROVENANCE-commit-map.txt) maps the old commit
  ids, which the R1–R3 qualification evidence cites, to the ids in this
  repository.
- `<Module>/` holds each module's former README, its stage notes (`FS01-*`,
  `FS02-*`, `P01-*`, `P02-*`, `P03*`, `WAVE1*`) and its qualification scripts
  under `Tools/`. The scripts still use the paths and package layout of the old
  repository; they are reworked for the 1.0.0 operator runs on ARM64 and
  physical machines.

Nothing in the build, the tests or CI depends on these files.
