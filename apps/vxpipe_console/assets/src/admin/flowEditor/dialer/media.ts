export type MediaEvent =
  | { type: "connected" | "disconnected" }
  | { type: "failed"; reason: "microphone_lost" | "media_failed" | "connection_timeout" | "handshake_timeout" }
  | { type: "playback"; blocked: boolean };

export class MediaFailure extends Error {
  constructor(readonly code: "unsupported" | "microphone_missing" | "microphone_blocked" | "microphone_busy" | "media_failed") {
    super("Could not open browser audio.");
  }
}

export type CallerMedia = {
  connect(exchange: (sdp: string) => Promise<RTCSessionDescriptionInit>): Promise<void>;
  microphone(muted: boolean): void;
  speaker(muted: boolean): Promise<void>;
  expectReady(): void;
};

async function acquire(signal: AbortSignal) {
  signal.throwIfAborted();
  if (!navigator.mediaDevices?.getUserMedia || typeof RTCPeerConnection !== "function") {
    throw new MediaFailure("unsupported");
  }
  try {
    return await navigator.mediaDevices.getUserMedia({ audio: true });
  } catch (error) {
    const name = error instanceof Error || error instanceof DOMException ? error.name : "";
    if (name === "NotFoundError" || name === "OverconstrainedError") throw new MediaFailure("microphone_missing");
    if (name === "NotReadableError" || name === "TrackStartError") throw new MediaFailure("microphone_busy");
    throw new MediaFailure("microphone_blocked");
  }
}

// The private endpoint accepts one offer. Never trickle candidates through
// the ordinary session API, which has no editor scope.
async function localOffer(peer: RTCPeerConnection, signal: AbortSignal) {
  const offer = await peer.createOffer();
  signal.throwIfAborted();
  await peer.setLocalDescription(offer);
  signal.throwIfAborted();
  if (peer.iceGatheringState !== "complete") {
    await new Promise<void>((resolve, reject) => {
      const finish = () => {
        if (signal.aborted || peer.iceGatheringState === "complete") {
          signal.removeEventListener("abort", finish);
          peer.removeEventListener("icegatheringstatechange", finish);
          if (signal.aborted) reject(new MediaFailure("media_failed"));
          else resolve();
        }
      };
      signal.addEventListener("abort", finish);
      peer.addEventListener("icegatheringstatechange", finish);
      finish();
    });
  }
  const sdp = peer.localDescription?.sdp;
  if (!sdp) throw new MediaFailure("media_failed");
  return sdp;
}

function handshake(channel: RTCDataChannel, signal: AbortSignal, failed: () => void) {
  const id = crypto.randomUUID();
  let ready = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  channel.addEventListener("open", () => {
    channel.send(JSON.stringify({ id, label: "rtvi-ai", type: "client-ready", data: { version: "2.1.0" } }));
  }, {signal, once: true});
  channel.addEventListener("message", event => {
    if (typeof event.data !== "string" || ready) return;
    try {
      const response = JSON.parse(event.data);
      if (response?.id === id && response.label === "rtvi-ai" && response.type === "bot-ready" &&
          typeof response.data?.version === "string" && /^2[.][0-9]+[.][0-9]+$/.test(response.data.version)) {
        ready = true;
        clearTimeout(timer);
      }
    } catch { /* The private inspection endpoint owns all displayed content. */ }
  }, {signal});
  signal.addEventListener("abort", () => clearTimeout(timer), {once: true});
  return () => {
    // Entry can legitimately wait for a key before the server starts an agent.
    if (!ready && timer === undefined) timer = setTimeout(failed, 10_000);
  };
}

function output(signal: AbortSignal, emit: (event: MediaEvent) => void) {
  const audio = new Audio();
  let current: MediaStreamTrack | undefined;
  let attempt = 0;
  signal.addEventListener("abort", () => {
    audio.pause();
    audio.srcObject = null;
  }, {once: true});
  async function speaker(muted: boolean) {
    const token = ++attempt;
    audio.muted = muted;
    if (muted || !audio.srcObject || signal.aborted) return;
    let blocked = false;
    try { await audio.play(); }
    catch { blocked = true; }
    if (token === attempt && !signal.aborted) emit({type: "playback", blocked});
  }
  function receive(track: MediaStreamTrack) {
    if (track.kind !== "audio") return;
    current = track;
    track.addEventListener("ended", () => {
      if (track === current) emit({type: "failed", reason: "media_failed"});
    }, {signal});
    audio.srcObject = new MediaStream([track]);
    void speaker(audio.muted);
  }
  return { receive, speaker };
}

/** One microphone grant, peer and audio sink, tied to the same attempt. Abort releases all three. */
export async function openBrowserMedia(signal: AbortSignal, emit: (event: MediaEvent) => void): Promise<CallerMedia> {
  const stream = await acquire(signal);
  const release = () => stream.getTracks().forEach(track => track.stop());
  const track = stream.getAudioTracks()[0];
  if (signal.aborted || !track || track.readyState !== "live") {
    release();
    throw new MediaFailure("microphone_missing");
  }
  signal.addEventListener("abort", release, {once: true});
  track.addEventListener("ended", () => emit({ type: "failed", reason: "microphone_lost" }), {signal});
  const audio = output(signal, emit);
  let expectReady: (() => void) | undefined;
  let started = false;
  return {
    microphone(muted) { track.enabled = !muted; },
    speaker: audio.speaker,
    expectReady() { expectReady?.(); },
    async connect(exchange) {
      signal.throwIfAborted();
      if (started || track.readyState !== "live") throw new MediaFailure("media_failed");
      started = true;
      const peer = new RTCPeerConnection({ iceServers: [] });
      const timeout = setTimeout(() => emit({type: "failed", reason: "connection_timeout"}), 30_000);
      signal.addEventListener("abort", () => {
        clearTimeout(timeout);
        peer.close();
      }, {once: true});
      peer.addEventListener("connectionstatechange", () => {
        if (signal.aborted) return;
        const state = peer.connectionState;
        if (state === "connected") {
          clearTimeout(timeout);
          emit({type: "connected"});
        } else if (state === "disconnected") {
          emit({type: "disconnected"});
        } else if (state === "failed" || state === "closed") {
          emit({type: "failed", reason: "media_failed"});
        }
      }, {signal});
      peer.addEventListener("track", event => audio.receive(event.track), {signal});
      peer.addTrack(track, stream);
      const channel = peer.createDataChannel("chat", {ordered: true});
      signal.addEventListener("abort", () => channel.close(), {once: true});
      expectReady = handshake(channel, signal, () => emit({type: "failed", reason: "handshake_timeout"}));
      const sdp = await localOffer(peer, signal);
      signal.throwIfAborted();
      const answer = await exchange(sdp);
      signal.throwIfAborted();
      await peer.setRemoteDescription(answer);
    },
  };
}
