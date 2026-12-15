// VC Audio Guard page-world helper (Chromium only, "world": "MAIN").
// Catches media the isolated content script cannot see: Audio objects never
// attached to the document and elements inside shadow roots. It reports
// through DOM events that the isolated content script validates and forwards.

(() => {
  const g = window as unknown as { __vcagMain?: boolean };
  if (g.__vcagMain) return;
  g.__vcagMain = true;

  const proto = HTMLMediaElement.prototype;
  const originalPlay = proto.play;
  const ids = new WeakMap<HTMLMediaElement, number>();
  const live = new Map<number, WeakRef<HTMLMediaElement>>();
  const pausedByUs = new Set<number>();
  let counter = 0;

  /** Elements the isolated script already sees (in the light DOM of this document). */
  const visibleToContentScript = (el: HTMLMediaElement) => el.isConnected && el.getRootNode() === document;

  function emit(id: number, el: HTMLMediaElement): void {
    const state = el.ended ? "ENDED" : el.paused ? (el.isConnected || el.currentSrc ? "PAUSED" : "REMOVED") : "PLAYING";
    const detail = JSON.stringify({ id: String(id), state, muted: el.muted || el.volume === 0 });
    document.dispatchEvent(new CustomEvent("__vcag_media", { detail }));
  }

  function track(el: HTMLMediaElement): void {
    if (ids.has(el) || visibleToContentScript(el)) return;
    const id = ++counter;
    ids.set(el, id);
    live.set(id, new WeakRef(el));
    const update = () => emit(id, el);
    for (const type of ["play", "playing", "pause", "ended", "volumechange", "emptied"]) {
      el.addEventListener(type, update, { passive: true });
    }
  }

  proto.play = function (this: HTMLMediaElement, ...args: []) {
    try { track(this); } catch { /* never break the page */ }
    return originalPlay.apply(this, args);
  };

  document.addEventListener("__vcag_cmd", (event) => {
    const command = (event as CustomEvent).detail;
    for (const [id, ref] of live) {
      const el = ref.deref();
      if (!el) { live.delete(id); continue; }
      if (command === "pause" && !el.paused) { el.pause(); pausedByUs.add(id); }
      if (command === "resume" && pausedByUs.has(id) && el.paused) { originalPlay.call(el).catch(() => {}); }
    }
    if (command === "resume") pausedByUs.clear();
  });
})();
