// VC Audio Guard background (service worker / event page).
// Aggregates media reports from every tab and frame and relays them to the
// native app. The app makes every decision; this only reports state and
// carries out PAUSE_ALL / RESUME_ALL.

(() => {
  const api = typeof browser !== "undefined" ? browser : chrome;
  const HOST = "app.vcaudioguard.host";
  const SAFARI_APP = "app.vcaudioguard.VCAudioGuard";
  const HEARTBEAT_MS = 5000;
  const STALE_MS = 15000;
  const VERSION: string = api.runtime.getManifest().version;
  const isSafari = typeof navigator !== "undefined" && /Safari\//.test(navigator.userAgent)
    && !/Chrome\/|Chromium\/|Edg\/|Firefox\//.test(navigator.userAgent);

  const playing = new Map<string, PlayingEntry>();
  const activeTabs = new Set<number>();
  const pausedTabs = new Set<number>();
  let port: any = null;
  let reconnectDelay = 1000;
  let appConnected = false;

  const key = (tabId: number, frameId: number, mediaId: string) => `${tabId}:${frameId}:${mediaId}`;

  // MARK: Transport

  function post(message: OutboundMessage): void {
    if (isSafari) {
      // Safari: request/response through the app's extension handler. Replies carry queued commands.
      Promise.resolve(api.runtime.sendNativeMessage(SAFARI_APP, message))
        .then((reply: InboundMessage | undefined) => { setConnected(true); if (reply) onNative(reply); })
        .catch(() => setConnected(false));
      return;
    }
    if (!port) return;
    try { port.postMessage(message); } catch { port = null; }
  }

  function connect(): void {
    if (isSafari || port) return;
    try {
      port = api.runtime.connectNative(HOST);
    } catch {
      port = null;
      scheduleReconnect();
      return;
    }
    port.onMessage.addListener((message: InboundMessage) => onNative(message));
    port.onDisconnect.addListener(() => {
      port = null;
      setConnected(false);
      scheduleReconnect();
    });
    reconnectDelay = 1000;
    post({ v: 1, type: "HELLO", version: VERSION });
    heartbeat();
  }

  function scheduleReconnect(): void {
    setTimeout(connect, reconnectDelay);
    reconnectDelay = Math.min(reconnectDelay * 2, 30000);
  }

  function setConnected(connected: boolean): void {
    if (connected === appConnected) return;
    appConnected = connected;
    const badge = api.action ?? api.browserAction;
    badge?.setBadgeText?.({ text: connected ? "" : "!" });
    badge?.setBadgeBackgroundColor?.({ color: "#c98a00" });
    badge?.setTitle?.({ title: connected ? "VC Audio Guard: connected" : "VC Audio Guard: app not running" });
    if (connected) heartbeat();
  }

  function onNative(message: InboundMessage): void {
    if (!message || typeof message !== "object") return;
    if (message.type === "APP_STATUS") {
      setConnected(message.connected === true);
    } else if (message.type === "COMMAND") {
      setConnected(true);
      runCommand(message.command, message.id);
    } else if (message.type === "COMMANDS" && Array.isArray(message.commands)) {
      for (const command of message.commands) runCommand(command.command, command.id);
    }
  }

  // MARK: Commands

  async function runCommand(command: "PAUSE_ALL" | "RESUME_ALL", id: string): Promise<void> {
    if (typeof id !== "string") return;
    if (command === "PAUSE_ALL") {
      const tabs = new Set([...playing.values()].map((entry) => entry.tabId));
      const replies = await Promise.all([...tabs].map((tabId) => message(tabId, "pause")));
      tabs.forEach((tabId) => pausedTabs.add(tabId));
      post({ v: 1, type: "ACK", id, paused: replies.reduce((sum, n) => sum + n, 0) });
    } else if (command === "RESUME_ALL") {
      const tabs = [...pausedTabs];
      pausedTabs.clear();
      await Promise.all(tabs.map((tabId) => message(tabId, "resume")));
      post({ v: 1, type: "ACK", id, paused: 0 });
    }
  }

  /** Sends a command to a tab; every frame's content script acts on it. */
  async function message(tabId: number, command: "pause" | "resume"): Promise<number> {
    const payload: ContentCommand = { kind: "vcag-command", command };
    return Promise.resolve(api.tabs.sendMessage(tabId, payload))
      .then((reply: ContentCommandReply | undefined) => reply?.paused ?? 0)
      .catch(() => 0);
  }

  // MARK: Reports from pages

  function originOf(raw: unknown): string {
    if (typeof raw !== "string" || raw.length > 4096) return "";
    try {
      const parsed = new URL(raw);
      return parsed.protocol === "http:" || parsed.protocol === "https:" ? parsed.origin : "";
    } catch {
      return "";
    }
  }

  api.runtime.onMessage.addListener((msg: ContentMediaMessage, sender: any) => {
    if (!msg || msg.kind !== "vcag-media" || !sender?.tab || typeof sender.tab.id !== "number") return undefined;
    if (typeof msg.mediaId !== "string" || msg.mediaId.length > 64) return undefined;
    const tabId: number = sender.tab.id;
    const frameId: number = typeof sender.frameId === "number" ? sender.frameId : 0;
    // Only the origin (scheme + host) ever leaves the extension, never the path or query.
    const url = originOf(msg.url);
    if (sender.tab.active) activeTabs.add(tabId);
    const k = key(tabId, frameId, msg.mediaId);
    const wasPlaying = playing.has(k);
    if (msg.state === "PLAYING") {
      playing.set(k, { tabId, frameId, mediaId: msg.mediaId, muted: msg.muted === true, url, lastSeen: Date.now() });
      pausedTabs.delete(tabId);
    } else {
      playing.delete(k);
    }
    const previous = wasPlaying ? "PLAYING" : "other";
    // Re-affirmations of an unchanged PLAYING state only refresh lastSeen locally.
    if (!(msg.state === "PLAYING" && previous === "PLAYING")) {
      post({ v: 1, type: "MEDIA_STATE", tabId, frameId, mediaId: msg.mediaId, state: msg.state, muted: msg.muted === true,
             url, tabActive: activeTabs.has(tabId) });
    }
    return undefined;
  });

  api.tabs.onRemoved.addListener((tabId: number) => {
    let had = false;
    for (const [k, entry] of playing) if (entry.tabId === tabId) { playing.delete(k); had = true; }
    activeTabs.delete(tabId);
    pausedTabs.delete(tabId);
    if (had) post({ v: 1, type: "TAB_CLOSED", tabId });
  });

  api.tabs.onActivated?.addListener((info: { tabId: number; windowId: number }) => {
    refreshActiveTabs().then(heartbeat);
    void info;
  });

  async function refreshActiveTabs(): Promise<void> {
    try {
      const tabs: Array<{ id?: number }> = await Promise.resolve(api.tabs.query({ active: true }));
      activeTabs.clear();
      for (const tab of tabs) if (typeof tab.id === "number") activeTabs.add(tab.id);
    } catch {
      // Keep the previous set.
    }
  }

  // MARK: Heartbeat

  function heartbeat(): void {
    const now = Date.now();
    for (const [k, entry] of playing) if (now - entry.lastSeen > STALE_MS) playing.delete(k);
    post({
      v: 1, type: "HEARTBEAT",
      playing: [...playing.values()].map((entry) => ({
        tabId: entry.tabId, frameId: entry.frameId, mediaId: entry.mediaId, muted: entry.muted, url: entry.url,
        tabActive: activeTabs.has(entry.tabId),
      })),
    });
  }

  setInterval(() => { refreshActiveTabs().then(heartbeat); }, HEARTBEAT_MS);

  // MARK: Install-time injection into tabs that were already open

  async function injectIntoOpenTabs(): Promise<void> {
    if (!api.scripting?.executeScript) return;
    const tabs: Array<{ id?: number; url?: string }> = await Promise.resolve(api.tabs.query({})).catch(() => []);
    for (const tab of tabs) {
      if (typeof tab.id !== "number") continue;
      Promise.resolve(api.scripting.executeScript({ target: { tabId: tab.id, allFrames: true }, files: ["js/content.js"] }))
        .catch(() => {});
    }
  }

  api.runtime.onInstalled?.addListener(() => { injectIntoOpenTabs(); });

  connect();
  if (isSafari) { post({ v: 1, type: "HELLO", version: VERSION }); heartbeat(); }
})();
