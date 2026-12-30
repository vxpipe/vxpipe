// Observe the production peer and audio element without consuming or
// synthesizing any Call Details events. Audio samples come from WebRTC.
(() => {
  const probe = window.structuredProbe;
  const dialer = window.dialerProbe = { microphones: [], sinks: [] };
  const getMedia = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
  navigator.mediaDevices.getUserMedia = async constraints => {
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
