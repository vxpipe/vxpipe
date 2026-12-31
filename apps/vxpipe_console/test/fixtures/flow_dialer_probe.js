// Observe the production peer and audio element without consuming or
// synthesizing any Call Details events. Audio samples come from WebRTC.
(() => {
  const probe = window.structuredProbe;
  const dialer = window.dialerProbe = { microphones: [], sinks: [] };
  // Keep the update pending until the operator has made the next choice.
  // All other requests go through the real transport, including retries.
  dialer.holdDraftSave = ({ fail = false } = {}) => {
    const fetch = window.fetch;
    window.fetch = (input, init) => {
      if (init?.method !== "PUT" || !/\/flows\/[^/]+$/.test(new URL(input, location.href).pathname)) {
        return fetch(input, init);
      }
      window.fetch = fetch;
      return new Promise(resolve => {
        dialer.releaseSave = () => {
          delete dialer.releaseSave;
          resolve(fail
            ? Response.json({error: {code: "flow_authoring_unavailable"}}, {status: 503})
            : fetch(input, init));
        };
      });
    };
  };
  // Count subscriptions and scan for private briefing markers without
  // retaining response bodies, session material or request headers.
  dialer.watchTraffic = markers => {
    dialer.subscriptions = dialer.observations = 0;
    dialer.leaked = false;
    dialer.containsPrivate = text => markers.some(marker => text.includes(marker));
    for (const kind of ["WebSocket", "EventSource"]) {
      window[kind] = new Proxy(window[kind], {
        construct(Target, args) {
          dialer.subscriptions++;
          return Reflect.construct(Target, args);
        },
      });
    }
    const fetch = window.fetch;
    window.fetch = async (...args) => {
      const briefing = dialer.briefing;
      const afterHandshake = probe.events.some(event => event.type === "bot-ready");
      const response = await fetch(...args);
      const path = new URL(response.url).pathname;
      if (path.includes("/dialer/")) {
        const content = await response.clone().text();
        if (dialer.containsPrivate(content)) dialer.leaked = true;
        if (afterHandshake && response.ok && path.endsWith("/dialer/status")) {
          const status = JSON.parse(content);
          dialer.menuReady = status.media === "connected" && status.ready === true && !!status.activation_id;
        }
        if (response.ok && path.endsWith("/dialer/observe")) {
          dialer.observations++;
          if (briefing) dialer.inspectedBriefing = true;
        }
      }
      return response;
    };
  };
  const getMedia = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
  navigator.mediaDevices.getUserMedia = async constraints => {
    if (dialer.holdPermission) {
      dialer.holdPermission = false;
      const allowed = await new Promise(resolve => { dialer.answer = resolve; });
      delete dialer.answer;
      if (!allowed) throw new DOMException("Test microphone refusal", "NotAllowedError");
    }
    const stream = await getMedia(constraints);
    dialer.microphones.push(...stream.getAudioTracks());
    return stream;
  };
  window.Audio = new Proxy(Audio, {
    construct(Target, args) {
      const sink = Reflect.construct(Target, args);
      const play = sink.play.bind(sink);
      sink.play = async () => {
        if (dialer.blockOnce) {
          dialer.blockOnce = false;
          dialer.blockedStream = sink.srcObject;
          throw new DOMException("Test blocked playback", "NotAllowedError");
        }
        return play();
      };
      dialer.sinks.push(sink);
      return sink;
    },
  });
  // Send HI (dot groups of four and two) into the negotiated audio
  // sender. Keep the stream active below the local recognition threshold
  // for endpointing. Restore the granted microphone before testing mute.
  dialer.speak = async () => {
    const sender = probe.peers[0].getSenders().find(s => s.track?.kind === "audio");
    const microphone = sender.track;
    const context = new AudioContext();
    await context.resume();
    const output = context.createMediaStreamDestination();
    const [track] = output.stream.getAudioTracks();
    await sender.replaceTrack(track);
    const oscillator = context.createOscillator();
    oscillator.frequency.value = 700;
    const volume = context.createGain();
    volume.gain.value = 0.015;
    oscillator.connect(volume).connect(output);
    const start = context.currentTime + 0.4;
    for (const i of [0, 2, 4, 6, 10, 12]) {
      volume.gain.setValueAtTime(0.13, start + i * 0.06);
      volume.gain.setValueAtTime(0.015, start + (i + 1) * 0.06);
    }
    oscillator.start();
    oscillator.stop(start + 8);
    dialer.restore = async () => {
      await sender.replaceTrack(microphone);
      track.stop();
      await context.close();
      return true;
    };
    return true;
  };
  return true;
})();
