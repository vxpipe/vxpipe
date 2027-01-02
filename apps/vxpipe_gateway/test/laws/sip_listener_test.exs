defmodule Vxpipe.Gateway.Telephony.SIP.ListenerLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.Gateway.Telephony.SIP.Listener

  @moduletag :laws

  # Runtime parsing bounds both limits. Peers and registration bindings are opaque here.
  laws "entry and pending limits preserve routing and apply independently" do
    law(default_options(),
      expects: Listener.options([:peer], nil, nil, nil) == [peers: [:peer], routing: :loose_proxy]
    )

    law(registered_default(),
      expects:
        Listener.options([:peer], :grant, nil, nil) ==
          [binding: :grant, peers: [:peer], routing: :loose_proxy]
    )

    law(local_limit(),
      expects:
        Listener.options([:peer], nil, 1, nil) == [
          entry_limit: 1,
          peers: [:peer],
          routing: :loose_proxy
        ]
    )

    law(registered_limit(),
      expects:
        Listener.options([:peer], :grant, 1000, nil) ==
          [entry_limit: 1000, binding: :grant, peers: [:peer], routing: :loose_proxy]
    )

    law(local_pending_only(),
      expects:
        Listener.options([:peer], nil, nil, 128) ==
          [pending_limit: 128, peers: [:peer], routing: :loose_proxy]
    )

    law(both_limits_on_registration(),
      expects:
        Listener.options([:peer], :grant, 1000, 32) ==
          [
            pending_limit: 32,
            entry_limit: 1000,
            binding: :grant,
            peers: [:peer],
            routing: :loose_proxy
          ]
    )
  end
end
