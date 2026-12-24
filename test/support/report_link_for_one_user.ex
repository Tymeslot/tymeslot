defmodule Tymeslot.Test.ReportLinkForOneUser do
  @moduledoc """
  A `Tymeslot.AbuseReports.PageLinkPolicy` that offers the report link on
  one user's pages only: the user id under `:test_report_link_user_id`, set
  with `Tymeslot.ConfigTestHelpers.with_scoped_config/3`. Its answer follows
  from the id it is asked about, so a test sees which host the policy was
  asked for.
  """

  @behaviour Tymeslot.AbuseReports.PageLinkPolicy

  alias Tymeslot.AbuseReports.PageLinkPolicy
  alias Tymeslot.AppEnv

  @impl PageLinkPolicy
  def show_page_link?(user_id),
    do: user_id == AppEnv.get_env(:tymeslot, :test_report_link_user_id)
end
