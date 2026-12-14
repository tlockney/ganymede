import { type DebugKernel, extractRichContent, richInspectVariable } from './variables';

/**
 * Writes text to the clipboard from a click (#1196, #1304). The write starts inside the click:
 * browsers (WebKit, Firefox) refuse one that waits on the kernel first. Text that is `ready`
 * is written at once; otherwise the write is handed a promise of the text (`ClipboardItem`),
 * which keeps the gesture, or waits for it where `ClipboardItem` is missing. Rejects when the
 * write is refused or the text went stale (`pending` resolved null).
 */
export function writeClipboard(
  ready: string | null,
  pending: () => Promise<string | null>,
): Promise<void> {
  const clip = typeof navigator !== 'undefined' ? navigator.clipboard : undefined;
  const writeText = (text: string): Promise<void> =>
    clip?.writeText ? clip.writeText(text) : Promise.reject(new Error('no clipboard'));
  try {
    if (ready !== null) return writeText(ready);
    const promised = pending();
    if (clip?.write && typeof ClipboardItem !== 'undefined') {
      try {
        const blob = promised.then(text =>
          text === null
            ? Promise.reject(new Error('stale'))
            : new Blob([text], { type: 'text/plain' }),
        );
        return clip.write([new ClipboardItem({ 'text/plain': blob })]);
      } catch {
        // A browser whose ClipboardItem takes no promise: wait for the text instead.
      }
    }
    return promised.then(text =>
      text === null ? Promise.reject(new Error('stale')) : writeText(text),
    );
  } catch (e) {
    return Promise.reject(e);
  }
}

/**
 * The kernel's full text form of the variable `inspectName`, as the dialog copies it (#1304): fetches its rich bundle
 * and takes the text Copy puts on the clipboard. `found` is false when the kernel returned no
 * bundle (unsupported or failed); `text` is then the plain `fallback`, so a caller can copy the
 * summary or treat it as a failure and ask again.
 */
export async function fetchVariableCopyText(
  kernel: DebugKernel,
  inspectName: string,
  fallback: string,
): Promise<{ text: string; found: boolean }> {
  const bundle = await richInspectVariable(kernel, inspectName);
  return { text: extractRichContent(bundle, fallback).copyText, found: bundle !== null };
}
