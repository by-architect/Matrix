# Licenses in this folder

The workspaces plugin is part of this repository and under its license
(GNU GPL 3.0, LICENSE at the top), except these files, which come from or
are ported from Zen Browser (<https://github.com/zen-browser/desktop>) and
stay under the Mozilla Public License 2.0 (<http://mozilla.org/MPL/2.0/>), as
noted at the top of each:

| File | From Zen |
|---|---|
| `icons/selectable/*.svg` | the space icons, `src/browser/themes/shared/zen-icons/common/selectable` (only Mozilla's build comments taken off) |
| `theme.py` | a port of the color math of `src/zen/spaces/ZenGradientGenerator.mjs` and the color presets of `src/browser/base/content/zen-panels/theme-picker.inc` |
| `zen_folder.py` | the folder icon of `src/zen/folders/ZenFolder.mjs` and `zen-folder-icon.inc.css` |
| `zen_sync.py` | the Spaces sync records: a port of `src/zen/sync/ZenSpacesSyncModel.sys.mjs` (how spaces, folders, tabs and containers become records) and `ZenSpacesSyncApplier.sys.mjs` (how incoming records go in) |

The MPL 2.0 lets these files be shared inside a larger work under another
license, as long as they keep their notice and stay under the MPL (with
their source available, as here).

Zen's other icons (the Nucleo set) may not be copied, and are not: the
sidebar draws its own (`icons.py`). The sidebar's sizes and colors follow
Zen's design; no Zen logo or artwork is included.

The sync's network part (`../zensync/zensync.py`: Mozilla's sign-in, the
token server, Firefox Sync's storage and encryption) is written from those
protocols' documentation, not from Zen's or Firefox's code, and is under the
repository's GPL 3.0 like the rest.
