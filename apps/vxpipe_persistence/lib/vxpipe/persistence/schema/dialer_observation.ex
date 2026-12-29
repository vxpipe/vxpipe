defmodule Vxpipe.Persistence.Schema.DialerObservation do
  @moduledoc false
  use Ecto.Schema
  @derive {Inspect, only: [:capability, :outcome]}
  schema "flow_dialer_observations" do
    field(:call_id, Ecto.UUID)
    field(:public_id, :string)
    field(:attempt_id, :string)

    field(:capability, Ecto.Enum,
      values: [
        :model_inference,
        :speech_to_text,
        :text_to_speech,
        :speech_to_speech,
        :tool,
        :telephony,
        :decisions
      ]
    )

    field(:delivery_id, :string)
    field(:source_sequence, :integer)
    field(:provider, :map)
    field(:attribution, :map)
    field(:measurement, :map)
    field(:outcome, Ecto.Enum, values: [:in_progress, :succeeded, :failed, :cancelled, :unknown])
    field(:observed_at, :utc_datetime_usec)
  end
end
