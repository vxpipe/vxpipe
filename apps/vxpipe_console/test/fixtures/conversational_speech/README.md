# WebRTC speech samples

The first question asks the agent to invoke the clock. The second asks for a sound check.
The interruption test asks for a continuous count, then stops the count with a sound check.
All four recordings are synthetic mono PCM at 24 kHz. None contains the expected reply.

Recreate with FFmpeg using the Flite filter from this directory.

```sh
ffmpeg -f lavfi -i "flite=text='Please check the current time using the clock tool.':voice=slt" -ar 24000 -ac 1 -f s16le clock_24k_mono_s16le.pcm
ffmpeg -f lavfi -i "flite=text='This is a sound check. Can you hear me?':voice=slt" -ar 24000 -ac 1 -f s16le sound_24k_mono_s16le.pcm
ffmpeg -f lavfi -i "flite=text='Please count out loud from one to thirty without pausing.':voice=slt" -ar 24000 -ac 1 -f s16le count_24k_mono_s16le.pcm
ffmpeg -f lavfi -i "flite=text='Stop counting and give me the sound check response right now.':voice=slt" -ar 24000 -ac 1 -f s16le stop_24k_mono_s16le.pcm
```
