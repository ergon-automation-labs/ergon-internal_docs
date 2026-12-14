defmodule BotArmyInternalDocs.NATS.DoorContractTest do
  @moduledoc """
  A door answers or it refuses. It does not go quiet.

  Measured 2026-12-14: `internal_docs.query` and `internal_docs.search` answered
  nothing when asked without a `query` — the catch-all routed, logged at debug,
  and returned `:ok`. The fleet census reported both doors dead while they worked
  for anyone who sent the field. The same consumer also had no dispatch guard, so
  a DB handle going away inside a handler took every door down with it.
  """
  use ExUnit.Case, async: true

  alias BotArmyInternalDocs.NATS.Consumer

  defp refute_raise(fun) do
    fun.()
  rescue
    exception -> flunk("expected no raise, got #{Exception.message(exception)}")
  catch
    kind, reason -> flunk("expected no exit/throw, got #{inspect({kind, reason})}")
  end

  defp refusal!(topic, payload) do
    case Consumer.contract_answer(topic, payload) do
      {:refuse, body} -> body
      :ok -> flunk("#{topic} with #{inspect(payload)} should have been refused, but was accepted")
    end
  end

  describe "the door that needs a query" do
    test "refuses a body with no query, naming the field" do
      for topic <- ~w(internal_docs.query internal_docs.search) do
        body = refusal!(topic, %{})
        decoded = Jason.decode!(body)

        assert decoded["code"] == "missing_fields"
        assert decoded["missing"] == ["query"]
        assert decoded["error"] =~ "query"
        assert decoded["error"] =~ topic
      end
    end

    test "a nil and a whitespace-only query are both absent" do
      for value <- [nil, "", "   "] do
        assert %{"missing" => ["query"]} =
                 Jason.decode!(refusal!("internal_docs.search", %{"query" => value}))
      end
    end

    test "accepts a real query — the refusal is about absence, not about asking" do
      assert Consumer.contract_answer("internal_docs.search", %{"query" => "nats"}) == :ok
      assert Consumer.contract_answer("internal_docs.query", %{"query" => "nats"}) == :ok
    end

    test "a door the table does not name is left alone" do
      assert Consumer.contract_answer("internal_docs.source.list", %{}) == :ok
    end
  end

  describe "the dispatch guard" do
    test "a handler that raises answers instead of killing the consumer" do
      # `%{"query" => 123}` passes the blank check (an integer is not blank) and
      # then raises inside the handler — the shape that used to terminate the
      # consumer and silence every door this bot serves.
      msg = %{topic: "internal_docs.query", body: ~s({"payload":{"query":123}}), reply_to: nil}

      assert Consumer.dispatch_guarded(msg, %{}) == :ok
    end

    test "an undecodable body does not raise either" do
      msg = %{topic: "internal_docs.search", body: "not json at all", reply_to: nil}

      # The point is that the call RETURNS. What it returns is the decode path's
      # business; the consumer's business is not dying.
      refute_raise(fn -> Consumer.dispatch_guarded(msg, %{}) end)
    end
  end
end
