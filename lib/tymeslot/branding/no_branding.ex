defmodule Tymeslot.Branding.NoBranding do
  @moduledoc "The default branding policy: nobody's material is branded."

  @behaviour Tymeslot.Branding.Policy

  alias Tymeslot.Branding.Policy

  @impl Policy
  def should_show_branding?(_user_id), do: false
end
