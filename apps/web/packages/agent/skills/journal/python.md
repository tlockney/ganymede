# Python in a journal (ipykernel)

A Python kernel runs in an environment someone set up, and has only
the packages installed there. Check before relying on one, and install
what's missing from the notebook so the next run knows it needs it.

## Libraries

```python
%pip install polars==1.31.0 matplotlib==3.10.3
```

Put the install in a cell of its own near the top, with exact versions,
and run it with `notebook_run_cells` so it stays in the notebook.
After installing a package that was already imported, run
`notebook_run_all` to restart the kernel and run every cell again.
A probe that checks for a package (`import polars`) can run with
`kernel_execute`; an install can't, since the next run needs it too.

## Output

A cell's last expression is its result. `IPython.display` builds rich
output, as cdp-kernel's `jupyter` global does in TypeScript:

```python
from IPython.display import display, Markdown, SVG, Image

display(Markdown(f"### Weekly failure rate\n\nAverage: **{avg:.1f}**"))
print(weekly.to_pandas().to_markdown(index=False))              # a table you can read back
display(SVG(svg_text))
display(Image(filename="chart.png"))

handle = display(Markdown("Starting"), display_id=True)    # show now
handle.update(Markdown(f"Processed {n} of {total}"))       # update in place
```

`to_pandas` needs pandas and pyarrow, and `to_markdown` needs
tabulate. You read outputs as plain text only: `display(Markdown(...))`
and a data frame's HTML show to you as their type, not their content,
so print the numbers you want to read back.

## Charts

matplotlib draws a PNG under the cell:

```python
import matplotlib.pyplot as plt

fig, ax = plt.subplots(figsize=(8, 4))
ax.bar(weeks, rates)
ax.set_ylabel("failed runs (%)")
fig.tight_layout()
```

Altair and Plotly draw in the frontend with JavaScript: a person sees
the chart, you see only text. You can't see a matplotlib image either,
so check the numbers in printed data before writing the finding,
and say what the chart is meant to show.

## Widgets

ipywidgets gives ready-made controls; `interact` wires one to a
function and redraws its output on each change:

```python
%pip install ipywidgets==8.1.7
```

```python
from ipywidgets import interact, IntSlider

@interact(min_runs=IntSlider(value=0, min=0, max=200, step=10))
def plot_from(min_runs):
    rows = weekly.filter(pl.col("runs") >= min_runs)
    fig, ax = plt.subplots(figsize=(8, 4))
    ax.bar(rows["week"], rows["failed"])
    plt.show()
```

You see only `text/plain` for a widget, and a published page shows only
that text, so follow the widget with a static chart for the value the
finding names.
