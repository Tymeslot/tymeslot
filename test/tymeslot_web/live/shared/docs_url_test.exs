defmodule TymeslotWeb.Live.Shared.DocsUrlTest do
  use ExUnit.Case, async: true
  @moduletag :docs

  import Tymeslot.ConfigTestHelpers

  alias TymeslotWeb.Live.Shared.DocsUrl

  test "article_link renders an anchor pointing at article_url" do
    with_scoped_config(:tymeslot, :docs_article_base_url, "https://docs.example.com")

    assert DocsUrl.article_link("slack", "our Slack docs") ==
             ~s(<a href="https://docs.example.com/slack" target="_blank" rel="noopener noreferrer" class="font-black text-turquoise-700 hover:text-turquoise-900 underline">our Slack docs</a>)
  end
end
