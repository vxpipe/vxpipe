import { DialerError } from "./api";
import { MediaFailure } from "./media";

export const denied = "You need edit access to test this flow.";
export const webStaff = "Browser calls to staff aren’t supported in the dialer. Choose a phone or SIP destination.";
export const outgoing = "The dialer supports incoming flows only.";
export const expired = "Your previous test call has expired. Start a new call to test this draft.";
export const microphoneBlocked = "Microphone blocked. Allow microphone access in your browser, then try again.";
export const missingDevice = "No microphone found. Check that it’s connected and try again.";
export const occupied = "You already have a test call in this workspace. End it before starting another.";
export const conflict = "Someone saved a newer revision. Review the changes in the editor before trying again.";

export function failureCode(error: unknown) {
  if (error instanceof DialerError) return error.denied ? "revoked" : error.code;
  return error instanceof MediaFailure ? error.code : "unavailable";
}

export function message(reason: string | null, connected: boolean) {
  switch (reason) {
    case "cancelled":
    case "hangup":
    case "no_key_pressed":
    case "remote_ended":
    case null: return undefined;
    case "unsupported": return "Use a secure browser connection with microphone and WebRTC support.";
    case "microphone_missing": return missingDevice;
    case "microphone_busy": return "Microphone unavailable. Check your audio settings or close other apps using it and try again.";
    case "microphone_blocked": return microphoneBlocked;
    case "microphone_lost": return "The microphone disconnected. Check your device and start another call.";
    case "invalid_draft": return "This draft can’t take a call yet. Check the issues in the editor.";
    case "web_staff_unsupported": return webStaff;
    case "outgoing_unsupported": return outgoing;
    case "stale_bindings": return "The flow’s services changed. Review the settings before trying again.";
    case "stale_revision": return conflict;
    case "revoked": return denied;
    case "preview_in_progress": return occupied;
    case "expired": return expired;
    case "limit": return "The call reached its duration limit.";
    case "handshake_timeout": return "The agent didn’t confirm the connection. Start another call.";
    case "connection_timeout": return "The call took too long to connect. Check your connection and try again.";
    case "hangup_unconfirmed": return "Couldn’t confirm hangup. Audio has stopped. Wait a moment before trying again.";
    case "media_failed":
    case "disconnected": return connected ? "The audio connection ended." : "Couldn’t connect browser audio. Try again.";
    default: return connected ? "Lost the connection to the test call." : "Couldn’t start a call with this draft. Check the flow and try again.";
  }
}
