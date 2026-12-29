defmodule Vxpipe.Console.OnboardingServicesTest do
  use ExUnit.Case, async: true
  use Lynx.Case

  @moduletag :laws

  # Inputs are the resolved grants for an actor who can already view setup.
  # React tests exercise the rendered actions and scoped credential dialogs.
  def editable?(platform_tab, platform_write, tenant_write) do
    if platform_tab, do: platform_write, else: tenant_write
  end

  laws "a destination never borrows write access from the other scope" do
    law(tenant_only(), expects: not editable?(true, false, true))
    law(platform_only(), expects: not editable?(false, true, false))
    law(shared(write), expects: editable?(true, true, write))
    law(local(write), expects: editable?(false, write, true))
  end

  # The tenant response already resolves inheritance. Only opening the shared
  # editor needs a platform directory read, even for an installation manager.
  def load_platform?(selected, platform_write), do: selected and platform_write

  laws "only the selected authorized platform tab requests the shared inventory" do
    law(tenant_tab(write), expects: not load_platform?(false, write))
    law(reader(), expects: not load_platform?(true, false))
    law(manager(), expects: load_platform?(true, true))
  end

  # Model one provider and binding name. A connected binding counts only for
  # an installed capability with a usable model, or a supported phone service.
  def covered?(installed, shared, override, local) do
    installed and if(override, do: local, else: shared)
  end

  laws "the checklist reports the tenant's effective connection" do
    law(same_check(),
      expects: covered?(true, true, false, false) == covered?(true, false, true, true)
    )

    law(same_gap(),
      expects: covered?(true, false, false, false) == covered?(true, false, true, false)
    )

    law(inherited(), expects: covered?(true, true, false, false))
    law(invalid_override(), expects: not covered?(true, true, true, false))
    law(tenant(shared), expects: covered?(true, shared, true, true))
    law(absent(shared, override, local), expects: not covered?(false, shared, override, local))
  end

  def ready?(stt, llm, tts, sts, _decisions, _telephony), do: sts or (stt and llm and tts)

  laws "voice readiness accepts either voice path independently of optional services" do
    law(speech(d, t), expects: ready?(false, false, false, true, d, t))
    law(pipeline(d, t), expects: ready?(true, true, true, false, d, t))
    law(no_model(d, t), expects: not ready?(true, false, true, false, d, t))
    law(optional_only(), expects: not ready?(false, false, false, false, true, true))
  end
end
