defmodule BotArmyInternalDocs.Ingestion.PollerTest do
  use ExUnit.Case
  @moduletag :ingestion

  alias BotArmyInternalDocs.Ingestion.Poller
  alias BotArmyInternalDocs.Schemas.DocSource

  test "Poller module exports run_fetch/0 and run_fetch/1" do
    Code.ensure_loaded(Poller)

    assert function_exported?(Poller, :run_fetch, 0)
    assert function_exported?(Poller, :run_fetch, 1)
  end

  describe "resolve_source/1" do
    test "accepts the bare struct DocSourceStore.get/1 actually returns" do
      source = %DocSource{id: "8b54df86-e62b-4529-aa1e-5e6e403dfbfa", name: "Bot Army Docs"}

      assert {:ok, ^source} = Poller.resolve_source(source)
    end

    test "reports a missing source instead of crashing" do
      assert :not_found = Poller.resolve_source({:error, :not_found})
    end

    test "a named ingest reaches poll_source instead of raising a CaseClauseError" do
      # The bug: handle_cast/2 matched {:ok, source}, but the store returns the struct,
      # so `internal_docs.ingest {"source_id": ...}` killed the Poller every time.
      source = %DocSource{id: "0e355e4c-84e0-4da1-b259-a822255aa7b2", name: "personal_os_docs"}

      assert {:ok, %DocSource{}} = Poller.resolve_source(source)
      refute match?(:not_found, Poller.resolve_source(source))
    end
  end
end
