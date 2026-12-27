defmodule Vxpipe.Console.MCPAuthenticationLabelsTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # A listed destination has been resolved. The bearer field already names its
  # method, unlike a registration token or client ID. React tests cover the DOM.
  def show_method?(viewing, method, _destination), do: viewing or method != :bearer

  laws "a listed method stays visible without repeating the bearer field label" do
    law(bearer(destination), expects: not show_method?(false, :bearer, destination))
    law(saved(method, destination), expects: show_method?(true, method, destination))
    law(oauth(destination), expects: show_method?(false, :oauth, destination))
  end
end
