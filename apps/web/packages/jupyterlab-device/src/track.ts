/**
 * Calls `watch` for every notebook panel a tracker has now and each it
 * adds later. A narrow shape of `INotebookTracker`, so tests can fake it.
 */
export interface TrackerLike<T> {
  forEach(fn: (panel: T) => void): void;
  readonly widgetAdded: {
    connect(slot: (sender: unknown, panel: T) => void): unknown;
  };
}

export function watchAll<T>(tracker: TrackerLike<T>, watch: (panel: T) => void): void {
  // Notebooks already open when the extension activates (a restored
  // workspace) never fire `widgetAdded`.
  tracker.forEach(watch);
  tracker.widgetAdded.connect((_, panel) => watch(panel));
}
