defmodule BotArmyInternalDocs.Ingestion.ChunkerTest do
  @moduledoc """
  Chunk sizing, against the shipped module.

  This file used to re-implement the splitting functions and test the copy. Both the
  copy and the original carried the same hole, so the suite stayed green while a
  markdown table shipped to the embedder as a single 39,279-byte chunk (measured in
  `ergon_internal_docs` on 2026-12-16: 200 of 26,915 chunks were over the model's
  2,048-token context, and all 200 had a vector that described only their first
  ~6,200 characters because the fallback provider truncated them silently).

  The lesson: assert on the code that runs. Nothing here mirrors an implementation.
  """
  use ExUnit.Case

  alias BotArmyInternalDocs.Ingestion.Chunker

  @max 2048

  defp table(rows) do
    header = "| symbol | verdict | stop | breakout | sector | bars as of |\n"
    sep = "|---|---|---|---|---|---|\n"

    body =
      Enum.map_join(1..rows, "", fn i ->
        "| SYM#{i} | refused | structure | none | Health Care | 2026-11-1#{rem(i, 9)} |\n"
      end)

    header <> sep <> body
  end

  defp squash(text), do: text |> String.replace(~r/\s+/, " ") |> String.trim()

  describe "split_by_headings/1" do
    test "splits single heading with content" do
      sections = Chunker.split_by_headings("# Introduction\n\nThis is the intro paragraph.")

      assert length(sections) == 1
      assert hd(sections).heading == "Introduction"
      assert hd(sections).content == "This is the intro paragraph."
    end

    test "splits multiple headings" do
      sections =
        Chunker.split_by_headings("# First\n\nFirst content.\n\n# Second\n\nSecond content.")

      assert length(sections) == 2
      assert Enum.at(sections, 0).heading == "First"
      assert Enum.at(sections, 1).heading == "Second"
    end

    test "handles content before the first heading" do
      sections = Chunker.split_by_headings("Preamble text.\n\n# First Heading\n\nFirst content.")

      assert length(sections) == 2
      assert Enum.at(sections, 0).heading == nil
      assert Enum.at(sections, 1).heading == "First Heading"
    end

    test "handles empty content" do
      assert length(Chunker.split_by_headings("")) <= 1
    end

    test "handles h2 and h3 headings" do
      sections =
        Chunker.split_by_headings("## Sub Title\n\nSub content.\n### Deeper\n\nDeeper content.")

      assert length(sections) == 2
      assert Enum.at(sections, 0).heading == "Sub Title"
      assert Enum.at(sections, 1).heading == "Deeper"
    end
  end

  describe "split_large_section/1 — ordinary prose" do
    test "keeps a small section as one chunk" do
      assert Chunker.split_large_section("Short content.") == ["Short content."]
    end

    test "splits on paragraph boundaries" do
      para = String.duplicate("word ", 600)
      chunks = Chunker.split_large_section(para <> "\n\n" <> para)

      assert length(chunks) >= 2
      assert Enum.all?(chunks, &(byte_size(&1) <= @max))
      # The separator between whole paragraphs is preserved, as it always was.
      assert Enum.join(chunks, "\n\n") |> squash() == squash(para <> "\n\n" <> para)
    end

    test "packs sentences when one paragraph exceeds the ceiling" do
      sentence = "This sentence exists only to consume bytes in a test. "
      long = String.duplicate(sentence, 120)

      chunks = Chunker.split_large_section(long)

      assert length(chunks) > 1
      assert Enum.all?(chunks, &(byte_size(&1) <= @max))
      assert Enum.join(chunks, " ") |> squash() == squash(long)
    end
  end

  describe "split_large_section/1 — the case that shipped broken" do
    test "a markdown table with no blank lines is sliced, not shipped whole" do
      doc = table(600)
      assert byte_size(doc) > 10 * @max, "fixture should be far past the ceiling"

      chunks = Chunker.split_large_section(doc)

      assert Enum.all?(chunks, &(byte_size(&1) <= @max)),
             "chunk sizes: #{inspect(Enum.map(chunks, &byte_size/1))}"

      assert length(chunks) >= div(byte_size(doc), @max)
      # Not one row per chunk either: a table should not degenerate into 600 pieces.
      assert length(chunks) <= div(byte_size(doc), div(@max, 4))
      assert Enum.join(chunks) |> squash() == squash(doc)
    end

    test "an oversized paragraph after an ordinary one is still split" do
      # The old code only descended into an oversized paragraph when no chunk was in
      # flight; otherwise it became the accumulator and shipped whole at the end.
      doc = String.duplicate("Ordinary prose. ", 60) <> "\n\n" <> table(400)

      chunks = Chunker.split_large_section(doc)

      assert Enum.all?(chunks, &(byte_size(&1) <= @max)),
             "chunk sizes: #{inspect(Enum.map(chunks, &byte_size/1))}"

      assert Enum.join(chunks) |> squash() == squash(doc)
    end

    test "text with no whitespace at all is cut on a character boundary" do
      blob = String.duplicate("abcdefghi", 900)
      chunks = Chunker.split_large_section(blob)

      assert Enum.all?(chunks, &(byte_size(&1) <= @max))
      assert Enum.all?(chunks, &String.valid?/1)
      assert Enum.join(chunks) == blob
    end

    test "multi-byte characters are never split in half" do
      blob = String.duplicate("世界は広い。", 900)
      chunks = Chunker.split_large_section(blob)

      assert Enum.all?(chunks, &(byte_size(&1) <= @max))
      assert Enum.all?(chunks, &String.valid?/1), "a cut landed inside a character"
      assert Enum.join(chunks) == blob
    end

    test "a single line longer than the ceiling is sliced at word boundaries" do
      line = String.duplicate("token ", 1000) |> String.trim()
      chunks = Chunker.split_large_section(line)

      assert Enum.all?(chunks, &(byte_size(&1) <= @max))
      # Slicing at a space keeps the words whole.
      assert Enum.all?(chunks, &(not String.ends_with?(&1, "toke")))
      assert Enum.join(chunks, " ") |> squash() == squash(line)
    end
  end
end
