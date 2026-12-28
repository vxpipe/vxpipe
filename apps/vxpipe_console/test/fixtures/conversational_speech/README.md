# WebRTC speech samples

The first question asks the agent to invoke the clock. The second asks for a sound check.
Neither recording contains the expected follow-up answer. Both are synthetic mono PCM at 24 kHz.

Recreate with FFmpeg using the Flite filter from this directory.

```sh
ffmpeg -f lavfi -i "flite=text='Please check the current time using the clock tool.':voice=slt" -ar 24000 -ac 1 -f s16le clock_24k_mono_s16le.pcm
ffmpeg -f lavfi -i "flite=text='This is a sound check. Can you hear me?':voice=slt" -ar 24000 -ac 1 -f s16le sound_24k_mono_s16le.pcm
```
