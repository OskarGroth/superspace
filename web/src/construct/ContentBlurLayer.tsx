// Single edge-to-edge localized optical blur layer masked by a content-hugging SoftBoxMask.
// Measures ONLY actual drawn content blocks inside its parent container so empty space
// (empty chat middle, empty sidebar bottom, empty note tail, open gutters) stays 100% sharp.

import { onSettled } from 'solid-js';
import {
  collectContentBlurRects,
  computeSoftBoxMask,
  fingerprintMaskRects,
  renderSoftMaskDataUrl,
} from './softBoxMask.ts';

const DEFAULT_MASK_FALLOFF_PX = 26;

export function ContentBlurLayer(props: { falloffPx?: number; class?: string } = {}) {
  let layerEl: HTMLDivElement | undefined;

  onSettled(() => {
    const el = layerEl;
    const host = el?.parentElement;
    if (!el || !host) return;

    const falloffPx = props.falloffPx ?? DEFAULT_MASK_FALLOFF_PX;
    const scratchCanvas = document.createElement('canvas');
    let lastFingerprint = '';
    let rafId = 0;
    let disposed = false;

    const recompute = () => {
      rafId = 0;
      if (disposed || !el.isConnected || !host.isConnected) return;
      const box = host.getBoundingClientRect();
      if (box.width < 16 || box.height < 16) return;

      const rects = collectContentBlurRects(host);
      const fp = fingerprintMaskRects(box.width, box.height, rects);
      if (fp === lastFingerprint) return;
      lastFingerprint = fp;

      if (rects.length === 0) {
        el.style.maskImage = 'none';
        el.style.webkitMaskImage = 'none';
        el.style.opacity = '0';
        return;
      }

      const mask = computeSoftBoxMask(box.width, box.height, rects, falloffPx);
      const url = renderSoftMaskDataUrl(mask, scratchCanvas);
      if (!url) return;

      const maskCss = `url("${url}")`;
      el.style.webkitMaskImage = maskCss;
      el.style.maskImage = maskCss;
      el.style.opacity = '1';
    };

    const schedule = () => {
      if (disposed || rafId !== 0) return;
      rafId = requestAnimationFrame(recompute);
    };

    const ro = new ResizeObserver(schedule);
    ro.observe(host);

    const mo = new MutationObserver((records) => {
      for (let i = 0; i < records.length; i++) {
        if (records[i]!.target !== el) {
          schedule();
          return;
        }
      }
    });
    mo.observe(host, {
      childList: true,
      subtree: true,
      characterData: true,
      attributes: true,
      attributeFilter: ['class', 'style', 'data-slot-id'],
    });

    const onScroll = () => schedule();
    host.addEventListener('scroll', onScroll, { capture: true, passive: true });
    window.addEventListener('resize', schedule, { passive: true });

    // Initial paint + settle pass after fonts/layout stabilize
    schedule();
    const settleTimer = setTimeout(schedule, 320);

    return () => {
      disposed = true;
      clearTimeout(settleTimer);
      if (rafId !== 0) cancelAnimationFrame(rafId);
      ro.disconnect();
      mo.disconnect();
      host.removeEventListener('scroll', onScroll, { capture: true });
      window.removeEventListener('resize', schedule);
    };
  });

  return <div ref={(el) => (layerEl = el)} class={['content-blur-layer', props.class]} aria-hidden="true" />;
}
