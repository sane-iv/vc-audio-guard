// Shared types for VC Audio Guard's extension scripts and background (protocol v1).
// Ambient so that content scripts stay classic scripts (no module syntax).

/** WebExtension namespace: `browser` (Firefox, Safari) or `chrome` (Chromium). Kept untyped on purpose. */
declare const chrome: any;
declare const browser: any;

type MediaStateName = "PLAYING" | "PAUSED" | "ENDED" | "REMOVED";

/** Content script → background. */
interface ContentMediaMessage {
  kind: "vcag-media";
  mediaId: string;
  state: MediaStateName;
  muted: boolean;
  url: string;
}

/** Background → content script. */
interface ContentCommand {
  kind: "vcag-command";
  command: "pause" | "resume";
}

interface ContentCommandReply {
  paused: number;
}

/** One playing media element as the background knows it. */
interface PlayingEntry {
  tabId: number;
  frameId: number;
  mediaId: string;
  muted: boolean;
  url: string;
  lastSeen: number;
}

/** Extension → native app. */
type OutboundMessage =
  | { v: 1; type: "HELLO"; version: string }
  | { v: 1; type: "MEDIA_STATE"; tabId: number; frameId: number; mediaId: string; state: MediaStateName; muted: boolean; url: string; tabActive: boolean }
  | { v: 1; type: "TAB_CLOSED"; tabId: number }
  | { v: 1; type: "HEARTBEAT"; playing: Array<{ tabId: number; frameId: number; mediaId: string; muted: boolean; url: string; tabActive: boolean }> }
  | { v: 1; type: "ACK"; id: string; paused: number };

/** Native app → extension. */
type InboundMessage =
  | { v: 1; type: "COMMAND"; command: "PAUSE_ALL" | "RESUME_ALL"; id: string }
  | { v: 1; type: "COMMANDS"; commands: Array<{ command: "PAUSE_ALL" | "RESUME_ALL"; id: string }> }
  | { v: 1; type: "APP_STATUS"; connected: boolean };
