/**
 * The few channels the card and settings windows may use. Every channel the
 * pages use has to be listed here, or the call is refused: the Local model's
 * Download button did nothing because its channel was missing
 * (test/channels.test.ts checks the pages against these lists, and these
 * lists against the channels main.ts and card.ts handle, listen to and send;
 * names only, it does not run a handler).
 */
export const send = new Set(['card:ready', 'card:button', 'card:caret', 'card:edit', 'card:rect', 'card:pointer-inside', 'card:drag', 'rec:started', 'rec:chunk', 'rec:lost'])
export const receive = new Set(['card:state', 'rec:start', 'rec:stop', 'history:changed', 'models:changed', 'local:changed', 'window:page', 'updates:changed'])
export const invoke = new Set(['settings:get', 'settings:update', 'settings:store-key', 'settings:open-key-page', 'settings:clear-history', 'settings:start-at-login', 'settings:open-log', 'settings:open-folder',
  'history:get', 'history:remove', 'history:copy', 'history:set-limit', 'history:open-settings', 'history:open', 'local:download', 'local:cancel', 'local:measure', 'local:remove',
  'cleanup:store-key', 'cleanup:open-key-page', 'cleanup:try', 'cleanup:cancel-try', 'recordings:transcribe', 'recordings:trash', 'recordings:trash-all', 'recordings:show', 'updates:get', 'updates:check', 'updates:download'])

