module Vxpipe.Gateway.WebRTC.OpusDecoder.Native

state_type "State"

spec create(sample_rate :: int) :: state

spec decode_packet(state, payload) :: payload

spec snapshot(state) ::
       {:ok :: label, position :: uint64, copy :: state} | {:error :: label, reason :: atom}

spec restore(state, copy :: state) :: atom
