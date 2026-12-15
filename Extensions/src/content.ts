// VC Audio Guard content script (isolated world, every frame).
// Reports whether media elements are playing. It reads only playback state and
// the page URL (the app reduces it to a host name); it never touches audio data.

(() => {
  const w = window as unknown as { __vcagContent?: boolean };
  if (w.__vcagContent) return; // already injected (e.g. by the install-time injector)
  w.__vcagContent = true;

  const api = typeof browser !== "undefined" ? browser : chrome;
  const REAFFIRM_MS = 5000;

  type Tracked = { ref: WeakRef<HTMLMediaElement>; last: string };
  const ids = new WeakMap<HTMLMediaElement, string>();
  const tracked = new Map<string, Tracked>();
  /** Page-world (detached/shadow DOM) media reported by main-world.js. */
  const pageWorld = new Map<string, { state: MediaStateName; muted: boolean }>();
  const pausedByUs = new Set<string>();
  let counter = 0;

  function idFor(el: HTMLMediaElement): string {
    let id = ids.get(el);
    if (!id) {
      id = `e${++counter}`;
      ids.set(el, id);
      tracked.set(id, { ref: new WeakRef(el), last: "" });
    }
    return id;
  }

  function stateOf(el: HTMLMediaElement): MediaStateName {
    if (!el.isConnected && el.paused) return "REMOVED";
    if (el.ended) return "ENDED";
    return el.paused ? "PAUSED" : "PLAYING";
  }

  function isMuted(el: HTMLMediaElement): boolean {
    return el.muted || el.volume === 0;
  }

  function send(mediaId: string, state: MediaStateName, muted: boolean): void {
    const message: ContentMediaMessage = { kind: "vcag-media", mediaId, state, muted, url: location.href };
    try {
      api.runtime.sendMessage(message)?.catch?.(() => {});
    } catch {
      // Extension reloaded or context invalidated: stop quietly.
    }
  }

  function report(el: HTMLMediaElement, force = false): void {
    const id = idFor(el);
    const entry = tracked.get(id)!;
    const state = stateOf(el);
    const muted = isMuted(el);
    const key = `${state}|${muted}`;
    if (!force && entry.last === key) return;
    entry.last = key;
    send(id, state, muted);
    if (state === "REMOVED" || state === "ENDED") {
      if (state === "REMOVED") tracked.delete(id);
    }
  }

  const events = ["play", "playing", "pause", "ended", "volumechange", "emptied", "abort", "loadstart"];
  for (const type of events) {
    document.addEventListener(type, (event) => {
      const target = event.target;
      if (target instanceof HTMLMediaElement) report(target);
    }, { capture: true, passive: true });
  }

  // Elements removed from the page: re-check tracked ones on DOM changes, cheaply.
  let checkScheduled = false;
  const observer = new MutationObserver(() => {
    if (checkScheduled || tracked.size === 0) return;
    checkScheduled = true;
    queueMicrotask(() => {
      checkScheduled = false;
      for (const [id, entry] of tracked) {
        const el = entry.ref.deref();
        if (!el) {
          if (entry.last.startsWith("PLAYING")) send(id, "REMOVED", false);
          tracked.delete(id);
        } else if (!el.isConnected) {
          report(el);
        }
      }
    });
  });
  const startObserving = () => observer.observe(document.documentElement ?? document, { childList: true, subtree: true });
  if (document.documentElement) startObserving(); else document.addEventListener("readystatechange", startObserving, { once: true });

  // Media already playing when the script arrived (install-time injection).
  const scan = () => document.querySelectorAll("audio, video").forEach((node) => {
    const el = node as HTMLMediaElement;
    if (!el.paused) report(el);
  });
  if (document.readyState !== "loading") scan(); else document.addEventListener("DOMContentLoaded", scan, { once: true });

  // Keep reports fresh so the app can drop stale ones if this page dies silently.
  setInterval(() => {
    for (const entry of tracked.values()) {
      const el = entry.ref.deref();
      if (el && stateOf(el) === "PLAYING") report(el, true);
    }
    for (const [id, media] of pageWorld) {
      if (media.state === "PLAYING") send(id, "PLAYING", media.muted);
    }
  }, REAFFIRM_MS);

  // Leaving the page (navigation, bfcache, close): nothing here plays any more.
  addEventListener("pagehide", () => {
    for (const [id, entry] of tracked) {
      if (entry.last.startsWith("PLAYING")) send(id, "REMOVED", false);
    }
    for (const [id, media] of pageWorld) {
      if (media.state === "PLAYING") send(id, "REMOVED", false);
    }
  });

  // Media the page world tracks (detached Audio objects, shadow DOM).
  document.addEventListener("__vcag_media", (event) => {
    const detail = (event as CustomEvent).detail;
    if (typeof detail !== "string" || detail.length > 200) return;
    try {
      const parsed = JSON.parse(detail) as { id: unknown; state: unknown; muted: unknown };
      if (typeof parsed.id !== "string" || !/^[0-9]{1,9}$/.test(parsed.id)) return;
      const state = parsed.state;
      if (state !== "PLAYING" && state !== "PAUSED" && state !== "ENDED" && state !== "REMOVED") return;
      const id = `w${parsed.id}`;
      const muted = parsed.muted === true;
      pageWorld.set(id, { state, muted });
      if (state === "REMOVED") pageWorld.delete(id);
      send(id, state, muted);
    } catch {
      // Ignore malformed page events.
    }
  });

  // Commands from the background: pause / resume what is playing in this frame.
  api.runtime.onMessage.addListener((message: ContentCommand, _sender: unknown, respond: (reply: ContentCommandReply) => void) => {
    if (!message || message.kind !== "vcag-command") return undefined;
    let count = 0;
    if (message.command === "pause") {
      for (const [id, entry] of tracked) {
        const el = entry.ref.deref();
        if (el && !el.paused) {
          el.pause();
          pausedByUs.add(id);
          count++;
        }
      }
      document.dispatchEvent(new CustomEvent("__vcag_cmd", { detail: "pause" }));
      for (const media of pageWorld.values()) if (media.state === "PLAYING") count++;
    } else if (message.command === "resume") {
      for (const id of pausedByUs) {
        const el = tracked.get(id)?.ref.deref();
        if (el && el.paused && el.isConnected) {
          el.play().catch(() => {});
          count++;
        }
      }
      pausedByUs.clear();
      document.dispatchEvent(new CustomEvent("__vcag_cmd", { detail: "resume" }));
    }
    respond({ paused: count });
    return undefined;
  });
})();
