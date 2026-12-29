defmodule Vxpipe.Console.ReleaseUpdatesLawsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Inputs represent the current installation grant, account kind and cache hit.
  # Endpoint tests check the grants and the serialized navigation response.
  def expose?(creator, superadmin, cached), do: cached and (creator or superadmin)

  laws "release metadata is only available to tenant creators and superadmins" do
    law(no_access(), expects: not expose?(false, false, true))
    law(offline(c, s), expects: not expose?(c, s, false))
    law(creator(), expects: expose?(true, false, true))
    law(superadmin(), expects: expose?(false, true, true))
  end

  # A validator represents a successful previous fetch with an ETag. HTTP
  # validation, elapsed time and version precedence are covered at runtime.
  def cached?(result, validator), do: result == :ok or (result == :not_modified and validator)

  laws "a release needs a valid response or a confirmed cached value" do
    law(refresh(v), expects: cached?(:ok, v))
    law(revalidate(), expects: cached?(:not_modified, true))
    law(unsolicited(), expects: not cached?(:not_modified, false))
    law(outage(v), expects: not cached?(:unavailable, v))
  end
end
