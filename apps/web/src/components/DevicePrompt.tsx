import { askMessage, type DevicePromptState, muteLabel } from '../lib/device-remote';

/**
 * A cell on a server kernel asked for something a browser allows only
 * after a click, such as the clipboard (ganymede-device's browser
 * fallback): one button runs it, Dismiss turns it down, and Mute turns
 * away every call from the kernel's server for the session (#1222).
 */
export function DevicePrompt({ prompt }: { prompt: DevicePromptState }) {
  return (
    <div className="pane-notice device-prompt" role="alert">
      <div className="pane-notice-text">
        <span className="pane-notice-message">{askMessage(prompt.asker)}</span>
        {prompt.preview !== undefined && (
          <span className="pane-notice-hint device-prompt-preview">
            {prompt.preview === ''
              ? '(empty text)'
              : prompt.preview.trim() === ''
                ? '(blank text)'
                : `“${prompt.preview}”`}
          </span>
        )}
      </div>
      <div className="pane-notice-actions">
        <button type="button" className="pane-notice-action" onClick={() => prompt.accept()}>
          {prompt.label}
        </button>
        <button type="button" className="pane-notice-dismiss" onClick={() => prompt.dismiss()}>
          Dismiss
        </button>
        {prompt.mute && (
          <button
            type="button"
            className="pane-notice-dismiss device-mute"
            onClick={() => prompt.mute!.mute()}
          >
            {muteLabel(prompt.mute.name)}
          </button>
        )}
      </div>
    </div>
  );
}
