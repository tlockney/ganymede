import { useLayoutEffect, useRef, type ReactNode } from 'react';

/** The custom property `.pane-notice` offsets its `top` by. */
export const TOP_BANNERS_HEIGHT = '--top-banners-h';

/**
 * The banners stacked at the top of a pane (offline, read-only, recovery).
 * It publishes its height as `--top-banners-h` on its parent, which the pane's
 * floating notices (connection lost, kernel died, device prompt, save errors)
 * add to their `top`: they sit below the banners instead of over a button in
 * them, such as Retry (#1383).
 */
export function TopBanners({ children }: { children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = ref.current;
    const parent = node?.parentElement;
    if (!node || !parent) return;
    const publish = () => parent.style.setProperty(TOP_BANNERS_HEIGHT, `${node.offsetHeight}px`);
    publish();
    const observer =
      typeof ResizeObserver === 'undefined' ? undefined : new ResizeObserver(publish);
    observer?.observe(node);
    return () => {
      observer?.disconnect();
      parent.style.removeProperty(TOP_BANNERS_HEIGHT);
    };
  }, []);
  return (
    <div className="pane-top-banners" ref={ref}>
      {children}
    </div>
  );
}
