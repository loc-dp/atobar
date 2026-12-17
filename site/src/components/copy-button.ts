/** How long the button shows its check mark (and the live region says "Copied"). */
export const COPIED_MS = 1500;

/**
 * Wires every server-rendered `[data-copy]` button: it ships `hidden`, so without JS (or without a
 * clipboard API) the command is plain, selectable text and no dead button shows. The status text is
 * announced by the button's sibling `[data-copy-status]` live region.
 */
export function initCopyButtons(root: ParentNode = document): void {
  const clipboard = navigator.clipboard;
  if (!clipboard || typeof clipboard.writeText !== 'function') return;

  for (const button of root.querySelectorAll<HTMLButtonElement>('[data-copy]')) {
    if (button.dataset.copyReady) continue;
    button.dataset.copyReady = 'true';
    button.hidden = false;

    const status = button.parentElement?.querySelector<HTMLElement>('[data-copy-status]') ?? null;
    let timer: ReturnType<typeof setTimeout> | undefined;

    button.addEventListener('click', async () => {
      try {
        await clipboard.writeText(button.dataset.copy ?? '');
      } catch {
        return; // Refused (no permission, insecure context): the text is still there to select.
      }
      clearTimeout(timer);
      button.dataset.state = 'copied';
      if (status) status.textContent = button.dataset.copiedLabel ?? '';
      timer = setTimeout(() => {
        delete button.dataset.state;
        if (status) status.textContent = '';
      }, COPIED_MS);
    });
  }
}
