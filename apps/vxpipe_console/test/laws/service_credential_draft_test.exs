defmodule Vxpipe.Console.ServiceCredentialDraftTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Model the form's committed provider and submission state. The first
  # observation equals the initial state even if the user has typed already.
  # The React tests dispatch that input before passive effects run.
  def clear?(provider, provider, status, status), do: false

  def clear?(provider, provider, _before, status),
    do: status in [:success, :conflict, :validation, :error]

  def clear?(_previous, _current, _before, _after), do: true

  laws "a credential draft survives mounting and metadata refresh, never a provider change" do
    law(fresh(), expects: not clear?(:one, :one, :idle, :idle))
    law(reopen(), expects: not clear?(:one, :one, :error, :error))
    law(refresh(), expects: not clear?(:one, :one, :validation, :validation))
    law(switch(), expects: clear?(:one, :two, :idle, :idle))
    law(start(), expects: not clear?(:one, :one, :idle, :submitting))
  end

  laws "completed submissions discard the entered secrets" do
    law(saved(), expects: clear?(:one, :one, :submitting, :success))
    law(duplicate(), expects: clear?(:one, :one, :submitting, :conflict))
    law(invalid(), expects: clear?(:one, :one, :submitting, :validation))
    law(failed(), expects: clear?(:one, :one, :submitting, :error))
  end
end
