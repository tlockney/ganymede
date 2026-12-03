/**
 * The built-in agent's view of the kernel's language service (#1151): the
 * pane's type errors and its definition lookup, reached through
 * `NotebookTarget.languageService` so `code_check` and `code_definition`
 * can answer without running code.
 *
 * The app's language service and type-errors comm count code cells (their
 * `cells` is the notebook's code cells, in order, and Markdown cells are
 * left out), while the agent reads a notebook by its cell index, Markdown
 * cells included. This maps between the two, so the agent names the cell a
 * person sees in `notebook_read`.
 */
import type { Notebook } from '@jupyterlab/notebook';
import type { AgentLanguageService, DefinitionSpot } from '@ganymede-ui/agent/types';
import type { LanguageService } from './language-service';
import type { TypeErrorsHandle } from './type-errors';

/** The notebook's code cells, in order, as the comms index them. */
function codeCells(notebook: Notebook) {
  return notebook.isDisposed ? [] : notebook.widgets.filter(w => w.model.type === 'code');
}

export function createAgentLanguageService(
  notebook: Notebook,
  typeErrors: Pick<TypeErrorsHandle, 'check'>,
  language: Pick<LanguageService, 'definitionAt'>,
): AgentLanguageService {
  return {
    check: (code, signal) => typeErrors.check(code, signal),

    async definition(cell, cursor, signal) {
      const cells = codeCells(notebook);
      const target = notebook.isDisposed ? undefined : notebook.widgets[cell];
      if (!target || target.model.type !== 'code' || target.isDisposed) return null;
      const index = cells.indexOf(target);
      if (index < 0) return null;
      const answer = await language.definitionAt(target, cursor, signal);
      if (answer === 'unavailable' || answer === null) return answer;
      // The answer's indexes name the code cells the request sent; map each
      // back to the notebook's own index.
      const spots: DefinitionSpot[] = [];
      for (const spot of answer) {
        const found = cells[spot.cell];
        const at = found ? notebook.widgets.indexOf(found) : -1;
        if (at >= 0) spots.push({ cell: at, start: spot.start, end: spot.end });
      }
      return spots;
    },
  };
}
