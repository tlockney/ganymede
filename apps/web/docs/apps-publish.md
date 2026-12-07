# Publish, run and export

Share a notebook as a web page, run it as a program with parameters, or
export it as Markdown or a script.

## Publishing a notebook

**Publish as Web Page…** (File menu and the toolbar's Share button on
the Mac, the Share or ⋯ menu on the iPad
and iPhone, the toolbar and the Command Palette in the browser) saves
the notebook as one self-contained `.html` page to read and share: the
page `ganymede nb publish` writes, with prose, charts and tables, light
and dark. It asks how code shows (folded under each result, shown or
hidden), the line under the title (today's date unless you change it),
and whether the page has a Download notebook button. The button is on
unless the code is hidden, since the copy holds the code.

The server makes the page from the saved file, so unsaved edits are
saved first. It runs no notebook code and loads nothing from the
network, and the server's folder, your home folder and the server's
token are replaced (`.`, `~`, `[token]`) wherever they appear; the
notebook copy behind the button gets the same replacements and leaves
out the notebook's metadata and recorded parameters. Read the page
before you share it: anything else a cell printed is in it.

The page arrives as a download: a save panel on the Mac, the share
sheet on the iPad and iPhone. It needs a Ganymede server newer than
0.10.0. An older Ganymede ignores the options, so the sheet says so and
nothing is downloaded (unsaved edits are still saved). It isn't offered
with no Ganymede server; on a connection to a Jupyter server, whose
export replaces nothing, the sheet refuses its page the same way.

## Running with parameters

**Run with Parameters…** (Cell menu on the Mac, the Run Cell menu on the iPad
and iPhone, the Command Palette and the toolbar in the browser) runs the notebook as a program, the way `ganymede execute -p
--results` does ([Programs](https://ganymede-server.com/docs/programs)):
top to bottom in a new kernel on the server, with the parameters you
type (a JSON object, such as `{"day": "mon"}`) in `jupyter.params`. The
sheet shows the results the notebook names with `jupyter.result`, or
where it failed. The notebook in the window doesn't change. The server
runs the notebook as this window shows it, unsaved edits included, while
the window is connected to it live; otherwise it runs the saved file. The field starts with the
parameters you last ran it with here, or else those `ganymede execute
-p` recorded in the notebook. **Save the executed notebook** keeps the run's outputs as a copy
under `runs/` (Ganymede 0.10 or later). Stop (or Esc) ends the run and
its kernel. It needs a Ganymede server, 0.8 or later; a Jupyter server
has no such run.

## Exporting a notebook

**Export As › Markdown** and **Script** (File menu and the toolbar's
Share button on the Mac, the Share or ⋯ menu
on the iPad and iPhone, the Command Palette and the toolbar
in the browser) save the notebook as a Markdown file or as its code in
the kernel's language (`.ts`, `.py`, …), as JupyterLab's Save and Export
Notebook As does. Markdown with images arrives as a zip of the text and
the images. The server makes the file from the saved notebook, so
unsaved edits are saved first. Unlike a published page, nothing is
replaced: like Download Notebook, the file holds what the notebook does.
Export needs a server connection, Ganymede or Jupyter.
