defmodule Tymeslot.Jobs.WorkerNameLiteralsTest do
  @moduledoc "See `Tymeslot.Test.WorkerNameLiterals`."
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag :unit

  alias Tymeslot.Test.WorkerNameLiterals

  test "no Oban worker's name is written out as a string in lib/" do
    names = WorkerNameLiterals.worker_names([:tymeslot])
    assert "Tymeslot.Workers.EmailWorker" in names

    assert WorkerNameLiterals.quoted("lib/**/*.{ex,exs}", names) == []
  end
end
