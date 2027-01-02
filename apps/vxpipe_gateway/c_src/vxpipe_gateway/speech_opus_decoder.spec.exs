module Vxpipe.Gateway.WebRTC.OpusDecoder.Native

state_type "State"

spec create(sample_rate :: int) :: state

spec decode_packet(state, payload) :: payload

spec decode_candidate(state, payload) :: payload

spec offer(state) ::
       {:ok :: label, window :: state, position :: uint64} | {:error :: label, reason :: atom}

spec reuse(state, window :: state, position :: uint64, packet :: payload) ::
       {:ok :: label, payload} | {:error :: label, reason :: atom}

spec retire(state) :: atom
