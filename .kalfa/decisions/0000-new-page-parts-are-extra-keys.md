# New page parts are extra keys, with their ink in assets

Locks, groups, layers, tables and placed handwriting are extra keys in the manifest at schema 2, and their ink is in files in `assets/` that are written once. We did not raise the schema version, because older versions would then open the notebook read-only, and we did not put ink inside the manifest, because every save would rewrite it all. Older versions can go on editing; the price is that they don't show the new parts or respect a lock, and that changed ink writes a whole new file.

## The format

**Any placed object** in a page's `items` takes three more keys:

- `locked`: true, or left out.
- `group`: an ID that the members of a group share on that page. Groups have one level only.
- `layer`: the ID of a layer. Left out, or not found on the page, it means the base layer.

**A page** takes `layers`, a list from back to front. Each entry has:

- `id` and `name`.
- `hidden`, `locked` and `base`: true, or left out.
- `ink`: the name of its ink file. No `ink` key means no ink.

The ink of the `base` entry is the page's own ink file in `ink/`. With no such entry, the base layer is at the back.

**A table** is an object with `kind: "table"`:

- `columns` and `rows` are ordered lists of `{id, length}`.
- `cells` is a list of `{row, column, text, ink}`. `row` and `column` are IDs, so moving a row touches no cell. Empty cells are left out.
- Cell ink is measured from the cell's top left corner, in the table's own points. The sum of the lengths is the table's own size; `w` and `h` are its size on the page.
- There are no merged cells and no styling.

**Handwriting** is an object with `kind: "ink"`. `ink` names its file. `inkSize` is `{width, height}`, the size of its own space, and `w` and `h` are measured against it.

**Object ink** is the ink of a layer, a cell or a handwriting object:

- It is a PencilKit drawing in `assets/` under a random name.
- A file is never written again. Changed ink gets a new file, because sync takes two files of one name for the same file.
- It can't be in `ink/`, where a file that no page has is taken for a lost page.
- Missing is not empty. Reading gives the drawing, "missing" or "unreadable". An unreadable file stays where it is. A name that leads out of `assets/` counts as missing.

**Unknown parts stay:**

- Every part keeps the keys this version doesn't know.
- A layer that can't be read stays after the entry it followed. A cell that can't be read stays in its list.
- A table with a row or column that can't be read is kept whole and not read as a table.
- An `ink` value that isn't a name makes its entry unreadable, never empty. This includes null.

Tables and handwriting are unknown content to screens and exports, which pass over them until their features draw them. When #29 draws layers, it must add them to `appearanceKey`, or old thumbnails stay.

## Sync

- Pages are still not merged. The newer notebook wins, and in a conflict the older one is kept as a copy. Each has all its own parts and ink.
- Object ink follows the rules for pictures. A notebook waits for it up to a day. A device that has a file puts it back in iCloud if it is gone from there. A file that turns up later is taken then.
- A device on an older version may have taken a notebook without its layer ink and kept no note of it. So the first sync after the update looks through the notebooks once more, under a flag of its own, `inkChecked`.

## Rules

1. **Existing notebooks** open as they are, with no conversion. The editor still saves the last-opened date and page, as before, and nothing else.
2. **An older version** edits the notebook and keeps every new part. It doesn't draw tables, handwriting objects or layer ink. It shows the objects of a hidden layer and can move locked ones. New ink goes to the base layer.
3. **Loose strokes into an object** (#25, #26): the strokes leave their layer's ink for a new file, moved so that their box starts at 0,0. The box gives `inkSize`, `w` and `h`. Strokes of two layers or two pages make one object each. Strokes keep their dates, and it is one undo step.
4. **Back again:** the object's scale, turn and place are applied to its strokes. They go on top of the ink of their layer, or of the base layer if theirs is gone.
5. **Saving, both ways:** the new place is saved before the old one lets go, so a crash can double strokes but never lose them. A save writes page ink before the manifest, so an object must be saved before its strokes leave the page's ink.
6. **A locked object** is skipped by the pen, the eraser and the lasso. This is a rule for features and has no key. A locked group is one whose members are all locked.
7. **A deleted layer** is kept for 30 days by the history that keeps deleted pages, not by a key in the page. #29 must add that, as history holds only whole pages and versions today. If the base layer is deleted, the one next to it becomes the base.
