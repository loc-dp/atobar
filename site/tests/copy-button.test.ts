// @vitest-environment happy-dom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { COPIED_MS, initCopyButtons } from '../src/components/copy-button';

const MARKUP = `
  <div class="code">
    <pre><code id="cmd">shasum -a 256 -c SHA256SUMS.txt</code></pre>
    <button type="button" class="copy" data-copy="shasum -a 256 -c SHA256SUMS.txt" data-copied-label="Copied" aria-label="Copy" hidden>Copy</button>
    <span class="visually-hidden" aria-live="polite" data-copy-status></span>
  </div>`;

let writeText: ReturnType<typeof vi.fn>;
const button = () => document.querySelector<HTMLButtonElement>('[data-copy]')!;
const status = () => document.querySelector<HTMLElement>('[data-copy-status]')!;

beforeEach(() => {
  vi.useFakeTimers();
  document.body.innerHTML = MARKUP;
  writeText = vi.fn().mockResolvedValue(undefined);
  Object.defineProperty(window.navigator, 'clipboard', { configurable: true, value: { writeText } });
});

afterEach(() => {
  vi.useRealTimers();
  document.body.innerHTML = '';
});

describe('initCopyButtons', () => {
  it('ships hidden (no JS, no button) and keeps the code as selectable text', () => {
    expect(button().hidden).toBe(true);
    expect(document.getElementById('cmd')!.textContent).toBe('shasum -a 256 -c SHA256SUMS.txt');
  });

  it('reveals the button when the clipboard API exists', () => {
    initCopyButtons(document);
    expect(button().hidden).toBe(false);
  });

  it('leaves the button hidden without a clipboard API', () => {
    Object.defineProperty(window.navigator, 'clipboard', { configurable: true, value: undefined });
    initCopyButtons(document);
    expect(button().hidden).toBe(true);
  });

  it('copies the exact command and announces "Copied" through the live region', async () => {
    initCopyButtons(document);
    button().click();
    await vi.waitFor(() => expect(writeText).toHaveBeenCalledWith('shasum -a 256 -c SHA256SUMS.txt'));
    await vi.waitFor(() => expect(status().textContent).toBe('Copied'));
    expect(button().dataset.state).toBe('copied');
  });

  it('resets the button and clears the announcement after a moment', async () => {
    initCopyButtons(document);
    button().click();
    await vi.waitFor(() => expect(button().dataset.state).toBe('copied'));
    vi.advanceTimersByTime(COPIED_MS + 10);
    expect(button().dataset.state).toBeUndefined();
    expect(status().textContent).toBe('');
  });

  it('stays quiet when the copy is refused', async () => {
    writeText.mockRejectedValue(new Error('denied'));
    initCopyButtons(document);
    button().click();
    await vi.waitFor(() => expect(writeText).toHaveBeenCalled());
    await Promise.resolve();
    expect(status().textContent).toBe('');
    expect(button().dataset.state).toBeUndefined();
  });

  it('wires each button once even if called twice', async () => {
    initCopyButtons(document);
    initCopyButtons(document);
    button().click();
    await vi.waitFor(() => expect(writeText).toHaveBeenCalled());
    expect(writeText).toHaveBeenCalledTimes(1);
  });
});
