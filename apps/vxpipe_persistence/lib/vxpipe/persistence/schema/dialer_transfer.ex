defmodule Vxpipe.Persistence.Schema.DialerTransfer do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:leg_id, :string, autogenerate: false}
  @derive {Inspect, only: []}
  schema "flow_dialer_transfers" do
    field(:run_id, Ecto.UUID)
    field(:operation, :binary)
    field(:participant_id, :string)
    field(:service_id, :string)
    field(:incarnation_id, :string)
  end
end
