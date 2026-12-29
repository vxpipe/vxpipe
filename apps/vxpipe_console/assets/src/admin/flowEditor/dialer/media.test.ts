import { afterEach, expect, test, vi } from "vitest";
import { openBrowserMedia } from "./media";

class Track extends EventTarget {
  kind = "audio";
  readyState = "live";
  enabled = true;
  stop = vi.fn(() => { this.readyState = "ended"; });
}
class Stream {
  constructor(public tracks: Track[]) {}
  getAudioTracks() { return this.tracks; }
  getTracks() { return this.tracks; }
}
class Channel extends EventTarget {
  send = vi.fn();
  close = vi.fn();
  message(value: unknown) { this.dispatchEvent(new MessageEvent("message", { data: JSON.stringify(value) })); }
}
class Peer extends EventTarget {
  channel = new Channel();
  connectionState = "new";
  iceGatheringState = "complete";
  localDescription = { type: "offer", sdp: "full-sdp" };
  createOffer = vi.fn(async () => ({ type: "offer", sdp: "before-gathering" }));
  setLocalDescription = vi.fn();
  setRemoteDescription = vi.fn();
  createDataChannel = vi.fn(() => this.channel);
  addTrack = vi.fn();
  close = vi.fn();
  state(name: string) {
    this.connectionState = name;
    this.dispatchEvent(new Event("connectionstatechange"));
  }
  track(track: Track) {
    this.dispatchEvent(Object.assign(new Event("track"), { track }));
  }
}
function setup() {
  const track = new Track();
  const stream = new Stream([track]);
  const microphone = vi.fn(() => Promise.resolve(stream));
  const peer = new Peer();
  const audio = { muted: false, srcObject: null as Stream | null, play: vi.fn(async () => {}), pause: vi.fn() };
  const events = vi.fn();
  const controller = new AbortController();
  const exchange = vi.fn<(sdp: string) => Promise<RTCSessionDescriptionInit>>().mockResolvedValue({type: "answer", sdp: "answer"});
  vi.stubGlobal("navigator", { mediaDevices: { getUserMedia: microphone } });
  vi.stubGlobal("RTCPeerConnection", class { constructor() { return peer; } });
  vi.stubGlobal("MediaStream", Stream);
  vi.stubGlobal("Audio", class { constructor() { return audio; } });
  return { track, stream, microphone, peer, audio, events, controller, exchange,
    open: () => openBrowserMedia(controller.signal, events) };
}
afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

test.each([["NotAllowedError", "microphone_blocked"], ["NotFoundError", "microphone_missing"], ["NotReadableError", "microphone_busy"],
  ["AbortError", "microphone_blocked"]])("handles %s without opening a peer", async (name, code) => {
  const f = setup();
  f.microphone.mockRejectedValue(new DOMException("device-specific message", name));
  await expect(f.open()).rejects.toMatchObject({code});
  expect(f.peer.addTrack).not.toHaveBeenCalled();
});

test("cancel while the native prompt is unanswered stops every late track", async () => {
  const f = setup();
  const another = new Track();
  f.stream.tracks.push(another);
  const grant = f.open();
  f.controller.abort();
  await expect(grant).rejects.toThrow();
  expect(f.track.stop).toHaveBeenCalledOnce();
  expect(another.stop).toHaveBeenCalledOnce();
  expect(f.peer.addTrack).not.toHaveBeenCalled();
  expect(f.events).not.toHaveBeenCalled();
});

test("offer includes gathered candidates and the granted track. Audio and input are independent", async () => {
  const f = setup();
  const media = await f.open();
  expect(f.microphone).toHaveBeenCalledExactlyOnceWith({audio: true});
  expect(f.peer.createOffer).not.toHaveBeenCalled();
  f.peer.iceGatheringState = "gathering";
  const connecting = media.connect(f.exchange);
  await vi.waitFor(() => expect(f.peer.setLocalDescription).toHaveBeenCalledOnce());
  expect(f.exchange).not.toHaveBeenCalled();
  f.peer.iceGatheringState = "complete";
  f.peer.dispatchEvent(new Event("icegatheringstatechange"));
  await connecting;
  expect(f.peer.addTrack).toHaveBeenCalledExactlyOnceWith(f.track, f.stream);
  expect(f.exchange).toHaveBeenCalledExactlyOnceWith("full-sdp");
  expect(f.peer.setRemoteDescription).toHaveBeenCalledExactlyOnceWith({type: "answer", sdp: "answer"});
  f.peer.state("connected");
  expect(f.events).toHaveBeenCalledWith({type: "connected"});
  const remote = new Track();
  f.audio.play.mockRejectedValueOnce(new DOMException("gesture needed", "NotAllowedError"));
  f.peer.track(remote);
  await vi.waitFor(() => expect(f.events).toHaveBeenCalledWith({type: "playback", blocked: true}));
  const active = f.audio.srcObject;
  expect(active?.tracks).toEqual([remote]);
  media.microphone(true);
  expect(f.track.enabled).toBe(false);
  await media.speaker(false);
  expect(f.audio.srcObject).toBe(active);
  expect(f.events).toHaveBeenLastCalledWith({type: "playback", blocked: false});
  await media.speaker(true);
  expect(f.audio.muted).toBe(true);
  media.microphone(false);
  expect(f.track.enabled).toBe(true);
  expect(f.audio.muted).toBe(true);
  expect(f.microphone).toHaveBeenCalledOnce();
  expect(f.exchange).toHaveBeenCalledOnce();
  f.controller.abort();
  expect(f.track.stop).toHaveBeenCalledOnce();
  expect(f.audio.pause).toHaveBeenCalledOnce();
  expect(f.audio.srcObject).toBeNull();
  expect(f.peer.close).toHaveBeenCalledOnce();
  expect(f.peer.channel.close).toHaveBeenCalledOnce();
});

test("Entry can wait before agent readiness. Only the matching bot-ready satisfies the deadline", async () => {
  vi.useFakeTimers();
  const f = setup();
  const media = await f.open();
  await media.connect(f.exchange);
  f.peer.state("connected");
  f.peer.channel.dispatchEvent(new Event("open"));
  const request = JSON.parse(f.peer.channel.send.mock.calls[0][0]);
  expect(request).toMatchObject({label: "rtvi-ai", type: "client-ready", data: {version: "2.1.0"}});
  await vi.advanceTimersByTimeAsync(65_000);
  expect(f.events.mock.calls).toEqual([[{type: "connected"}]]);
  media.expectReady();
  f.peer.channel.message({...request, type: "bot-ready", id: "another"});
  f.peer.channel.message({...request, label: "other", type: "bot-ready"});
  f.peer.channel.message({...request, type: "user-transcription"});
  f.peer.channel.message({...request, type: "bot-ready", data: {version: "1.0.0"}});
  await vi.advanceTimersByTimeAsync(9000);
  media.expectReady();
  await vi.advanceTimersByTimeAsync(1000);
  expect(f.events.mock.calls).toEqual([[{type: "connected"}], [{type: "failed", reason: "handshake_timeout"}]]);
  f.controller.abort();
});

test("early bot-ready and a brief disconnect do not force a new connection", async () => {
  vi.useFakeTimers();
  const f = setup();
  const media = await f.open();
  await media.connect(f.exchange);
  f.peer.state("connected");
  f.peer.channel.dispatchEvent(new Event("open"));
  const request = JSON.parse(f.peer.channel.send.mock.calls[0][0]);
  f.peer.channel.message({...request, type: "bot-ready"});
  media.expectReady();
  f.peer.state("disconnected");
  f.peer.state("connected");
  f.track.dispatchEvent(new Event("mute"));
  await vi.advanceTimersByTimeAsync(40_000);
  expect(f.events.mock.calls).toEqual([[{type: "connected"}], [{type: "disconnected"}], [{type: "connected"}]]);
  f.track.dispatchEvent(new Event("ended"));
  expect(f.events).toHaveBeenLastCalledWith({type: "failed", reason: "microphone_lost"});
  f.controller.abort();
  expect(f.peer.createOffer).toHaveBeenCalledOnce();
});

test("abort during ICE gathering does not send an offer or keep a timer", async () => {
  const f = setup();
  f.peer.iceGatheringState = "gathering";
  const media = await f.open();
  const opening = media.connect(f.exchange);
  await vi.waitFor(() => expect(f.peer.setLocalDescription).toHaveBeenCalledOnce());
  f.controller.abort();
  await expect(opening).rejects.toThrow();
  expect(f.exchange).not.toHaveBeenCalled();
  expect(f.track.stop).toHaveBeenCalledOnce();
});

test("unanswered transport and a failed peer both notify the owner", async () => {
  vi.useFakeTimers();
  const f = setup();
  const media = await f.open();
  await media.connect(f.exchange);
  await vi.advanceTimersByTimeAsync(30_000);
  expect(f.events).toHaveBeenCalledWith({type: "failed", reason: "connection_timeout"});
  f.controller.abort();
  const next = setup();
  await (await next.open()).connect(next.exchange);
  next.peer.state("failed");
  expect(next.events).toHaveBeenCalledWith({type: "failed", reason: "media_failed"});
  next.controller.abort();
});

test("an absent media API never requests audio and an ended device cannot start a call", async () => {
  const f = setup();
  f.track.readyState = "ended";
  await expect(f.open()).rejects.toMatchObject({code: "microphone_missing"});
  expect(f.track.stop).toHaveBeenCalledOnce();
  vi.stubGlobal("RTCPeerConnection", undefined);
  await expect(f.open()).rejects.toMatchObject({code: "unsupported"});
  expect(f.microphone).toHaveBeenCalledOnce();
});

test("a late playback rejection cannot override a deliberate Sound off", async () => {
  const f = setup();
  const media = await f.open();
  await media.connect(f.exchange);
  let reject!: () => void;
  f.audio.play.mockImplementationOnce(() => new Promise<void>((_, failed) => { reject = failed; }));
  f.peer.track(new Track());
  await media.speaker(true);
  reject();
  await Promise.resolve();
  expect(f.audio.muted).toBe(true);
  expect(f.events).not.toHaveBeenCalled();
  f.controller.abort();
});
