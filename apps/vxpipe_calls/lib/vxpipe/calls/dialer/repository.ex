defmodule Vxpipe.Calls.Dialer.Repository do
  @moduledoc "Durable private attempts, slot ownership, lease and retention. Independent of ordinary calls."
  alias Vxpipe.Calls.Dialer.{Draft, Run, Scope}

  @type context :: term()
  @type clock :: (-> DateTime.t()) | DateTime.t()
  @type verify :: (Run.t() -> :ok | {:error, term()})
  @type result :: {:ok, Run.t()} | {:error, atom()}
  @callback issue(context(), %Scope{}, %Draft{}, DateTime.t()) :: result()
  @callback fetch(context(), %Scope{}, binary(), clock()) :: result()
  @callback reserve(context(), %Scope{}, binary(), binary(), clock(), verify()) ::
              {:ok, Run.t(), :new | :existing} | {:error, atom()}
  @callback activate(context(), Run.t(), binary(), binary(), clock(), verify()) :: result()
  @callback replace_reviews(context(), %Scope{}, Run.t(), clock(), verify()) ::
              {:ok, [Run.t()]} | {:error, atom()}
  @callback renew(context(), %Scope{}, binary(), clock(), verify()) :: result()
  @callback stop(context(), %Scope{}, binary(), atom() | {:leave, atom()}, clock(), verify()) ::
              result()
  @callback finish(context(), Run.t(), atom(), clock()) :: result()
  @callback abandoned(context(), DateTime.t(), pos_integer()) ::
              {:ok, [Run.t()]} | {:error, atom()}
  @callback next_expiration(context()) :: {:ok, nil | DateTime.t()} | {:error, atom()}
  @callback purge(context(), DateTime.t(), pos_integer()) ::
              {:ok, non_neg_integer()} | {:error, atom()}
end
