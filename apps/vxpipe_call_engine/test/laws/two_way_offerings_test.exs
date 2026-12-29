defmodule Vxpipe.CallEngine.Speech.TwoWayOfferingLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  alias Vxpipe.CallEngine.Speech.TwoWay
  @moduletag :laws

  # Inputs are trusted declaration tags. Runtime tests cover the corresponding commands and events.
  laws "a continuous duplex stream cannot release on a turn boundary" do
    law(turns(), expects: TwoWay.output?(:turns, :generation_boundary, :room, :stop))
    law(duplex(), expects: TwoWay.output?(:continuous, :transcript_end, :provider, :mute))
    law(crossed(), expects: not TwoWay.output?(:continuous, :generation_boundary, :room, :stop))
    law(turn_hold(), expects: not TwoWay.output?(:turns, :generation_boundary, :room, :mute))

    law(duplex_hold(),
      expects: not TwoWay.output?(:continuous, :transcript_end, :provider, :stop)
    )
  end

  laws "protocol selection cannot swap a model's shape, timing or reasoning source" do
    law(equal_media(), expects: TwoWay.same_mode?({16_000, 24_000}, {16_000, 24_000}))
    law(reversed_media(), expects: not TwoWay.same_mode?({16_000, 24_000}, {24_000, 16_000}))
    law(same(), expects: TwoWay.same_mode?({:turns, :word, :native}, {:turns, :word, :native}))

    law(shape(),
      expects: not TwoWay.same_mode?({:turns, :word, :native}, {:continuous, :word, :native})
    )

    law(timing(),
      expects: not TwoWay.same_mode?({:turns, :word, :native}, {:turns, :burst, :native})
    )

    law(backend(),
      expects: not TwoWay.same_mode?({:turns, :word, :native}, {:turns, :word, :agent})
    )
  end
end
