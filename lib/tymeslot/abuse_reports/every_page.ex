defmodule Tymeslot.AbuseReports.EveryPage do
  @moduledoc "The default page link policy: every host's pages offer the report link."

  @behaviour Tymeslot.AbuseReports.PageLinkPolicy

  alias Tymeslot.AbuseReports.PageLinkPolicy

  @impl PageLinkPolicy
  def show_page_link?(_user_id), do: true
end
