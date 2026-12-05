defmodule Tymeslot.Integrations.Calendar.Shared.ReadPageSizeTest do
  use ExUnit.Case, async: true

  @moduletag :calendar

  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Integrations.Calendar.Shared.ReadPageSize

  test "a read keeps its own default when nothing overrides it" do
    without_scoped_config(:tymeslot, :calendar_read_page_size)
    assert ReadPageSize.get(1000) == 1000
  end

  test "the configured size overrides every read's default" do
    with_scoped_config(:tymeslot, :calendar_read_page_size, 2)
    assert ReadPageSize.get(1000) == 2
    assert ReadPageSize.get(500) == 2
  end

  test "a size that is not a positive integer is ignored" do
    with_scoped_config(:tymeslot, :calendar_read_page_size, 0)
    assert ReadPageSize.get(1000) == 1000
  end
end
