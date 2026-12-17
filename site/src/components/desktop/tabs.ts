export type TabKey = 'ArrowLeft' | 'ArrowRight' | 'Home' | 'End';

/** Roving-focus index for a horizontal tablist; arrows wrap at both ends. */
export function nextIndex(current: number, key: TabKey, count: number): number {
  switch (key) {
    case 'Home':
      return 0;
    case 'End':
      return count - 1;
    case 'ArrowLeft':
      return (current - 1 + count) % count;
    case 'ArrowRight':
      return (current + 1) % count;
  }
}
