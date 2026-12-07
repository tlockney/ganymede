# DuckDB console

A DuckDB prompt, in the Mac, iPad and iPhone apps and in a browser. Open
it with **New DuckDB Console** in the Command Palette, File > New DuckDB
Console on the Mac, or File > New DuckDB Console on the iPad.

On the iPad, iPhone and in a browser it opens in the window's page, where
a notebook would. Opening a notebook or file closes it, as it closes any
page; the notebook menus are disabled while it shows.

On the Mac it opens as a tab of its own, titled with the console's name
(see [Names and recent consoles](#names-and-recent-consoles)), for the
window's folder. The notebook in the tab you were
on stays open, and each New DuckDB Console is another tab with a new
engine. File > Close (⌘W) closes it like any tab. Opening a notebook or
data file from the console, or from the sidebar, opens it in another tab
(or brings forward the tab that shows it), and the console keeps running.
A console tab comes back on relaunch as the same console (its name and
statements), with a new engine and nothing read. The notebook menus are disabled and the
inspector hidden while it shows.

Type SQL in the box at the bottom. **Enter** runs it when it ends with a
`;` (a `;` inside a string or a comment doesn't count), and otherwise adds
a line; **Shift-Enter** runs it whatever it ends with. Several statements
pasted together run in order, and stop at the first error. **↑** and **↓**
walk what you entered, an input at a time, when the cursor is on the first or last line.
Each statement is kept above the box with its result: the rows as a table
you sort, page and filter as in a notebook (the first 10,000 rows of a
bigger result: the console reads a few batches past that and stops, so a
very big result can't fill the device's memory; the line above the table
says "more than 10,000 rows" when it cut the result off), or the row count, `OK`, or DuckDB's error, with the time
it took. An error stays in the scrollback and the console goes on.
Lists, structs, maps, intervals, blobs and timestamps show as the text
DuckDB writes for them. A decimal of up to 18 digits (such as
`DECIMAL(18,2)` money) shows as a number, rounded to double precision, so
it sorts and filters as one; a wider decimal shows as its exact text and
sorts as text. Columns of one name are
named as DuckDB names them (`x`, `x_1`, `x_2`). `.tables` shows the tables,
and `.schema <table>` describes one; a dot command takes its line and may
come between statements. An input entered while another still runs waits for it.

The box and the statements above it are highlighted as DuckDB SQL, in
the notebook's editor colors (light and dark). In a notebook, the text of a
template string tagged `sql` (`` jupyter.sql`select …` ``, `` sql`…` ``) in a
JavaScript or TypeScript cell is highlighted as DuckDB SQL too, with `${…}`
left as JavaScript, and a Markdown fence marked `duckdb` is highlighted the
same way. The first argument of ``jupyter.sql.query(`…`)`` is
highlighted as DuckDB SQL too, as a `sql` tag is.

DuckDB wasm is the build SQL in a notebook uses, in a worker of its own: the
first console fetches it (36 MB, once, then kept), and later ones run offline.
There is one DuckDB for as long as the console is open, so the tables you
create stay between statements, and its worker ends when the console
closes. Its tables and results aren't saved when it closes; the statements
that ran are (see below).

## Names and recent consoles

Each console has a name, "Console 1", "Console 2" and so on, the lowest
number no recent console on that server has. Click the name in the
console's header to change it: **Enter** keeps the new name, **Esc** or an
empty name leaves it as it was. On the Mac, File > Rename… does the same
for the console tab, and the tab's title shows the name.

Once a statement has run in a console, or you have renamed it, the page
keeps it as a recent console, per server, in the browser's local storage:
its name, folder, the statements and dot commands that ran without an error
(each as typed, in order), and when it was last used. A statement that
failed isn't kept. The 20 most recently used consoles are kept, with the
last 200 statements of each; results aren't. A console shown but never used
or renamed only holds its name while it is open, and isn't listed (closing it frees the name; on the Mac that relies on the page getting `pagehide` as its tab closes, and otherwise the name is freed after a day). Open one again from the **Recent…** menu in the
console's header (it lists the other recent consoles by name and folder),
**Open Recent Console: …** in the Command Palette, or File > Open Recent
Console on the Mac, which opens a tab. **Clear Recent Consoles** (that menu,
the palette and the File menu) empties the list; a console that is open then
starts its record over with only what you run after that.

A console opened again has its name and folder and shows its statements
without results, each marked "Not run in this session", on a new engine with
nothing read. **Run All Again** runs them in order, stopping at the first
error; the statements you run after that are added to the same record, not
a copy. On the Mac, opening a console that already has a tab brings that tab
forward; in the browser and on the iPad, the page's console is replaced by
the one you open, and opening the one that shows changes nothing. A console
whose folder you rename or move in the app follows it; deleting the folder
removes its recent consoles. A tab restored on relaunch is the same console,
but the recent list lives in the page's storage: clearing the app's website
data, or a private window, leaves only the folder.

A statement that names a CSV, TSV, JSON or Parquet file in the window's
folder (`select * from 'data/moons.csv'`) has the file read through the
server and given to DuckDB before the statement runs, the first time a
statement names it. The console reads a string as a file only in these places: as the table right after `FROM` or
any `JOIN`, after a comma in a `FROM` list (`from moons, 'extra.csv'`), after
`USING` in `DELETE` and `MERGE` (`delete from t using 'gone.csv' g where t.id = g.id`),
or after `describe`, `summarize`, `show`, `pivot`, `unpivot`, `pivot_wider` or
`pivot_longer`;
and as the first argument of a table function that reads a file:
`read_csv('data/moons.csv', header = true)`, `read_parquet`,
`read_json_auto` and the other `read_` functions, `parquet_scan` and the
other `parquet_` functions (`parquet_metadata`, `parquet_schema`, ...), and
`sniff_csv`. That first argument may be a list
(`read_csv(['a.csv', 'b.csv'])`). `'single quoted'`, `E'escape'` and
`$$dollar$$` strings all count, as DuckDB reads all three as names; a
`"double quoted"` name does not. A string anywhere else is a value and is left alone, so `where src = 'big.parquet'` and
`select '../x.csv'` run as written and read nothing. A path is relative to
the window's folder, and `..` can't leave it; a URL or an absolute path is
left to DuckDB. A file is read in full, up to what
the [data view](apps-mac.md#data-files) holds in memory: 8 MB for a CSV or TSV, 16 MB
for JSON and 64 MB for Parquet. A bigger file is refused with a note, since
a query over part of a file would answer wrongly; a notebook on a kernel can
query it. A file read once is not read again while the console is open, so
a change on disk shows after you open a new console (**New DuckDB Console**
again). Renaming or moving the folder, in the app or in the page's
sidebar, keeps the console and what it has read; deleting it closes the
console. A file that isn't there is DuckDB's error. The console can't write to the folder: `copy ... to`
makes a file DuckDB holds in memory only (rerun in an exported notebook on a
kernel, it writes a real file there).

**Export to Notebook** writes `duckdb-console.ipynb` in the folder (a number
after the name when it is taken) and opens it, which closes the console. It
has a `jupyter.sql.load` cell for each file the console read, loading it as a
table named for the file with `_file` after it (and `_2`, `_3` for files of
one name in different folders), then one `jupyter.sql` cell
for each statement that ran without an error, in order. The statements read
files by the paths you typed, relative to the notebook's folder, so a
TypeScript kernel that runs in the folder reruns the session. Exported
console queries that read local files by path work on the in-app and
browser kernels too, up to the same memory caps (8 MB CSV/TSV, 16 MB JSON,
64 MB Parquet).
