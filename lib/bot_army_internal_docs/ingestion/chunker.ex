defmodule BotArmyInternalDocs.Ingestion.Chunker do
  @moduledoc false
  require Logger

  alias BotArmyInternalDocs.Graph.DocGraph
  alias BotArmyInternalDocs.NATS.Publisher
  alias BotArmyInternalDocs.Stores.DocChunkStore

  @max_chunk_bytes 2048

  def chunk_document(%{content: content, path: path, name: name}, source_id) do
    tenant_id = "00000000-0000-0000-0000-000000000001"

    sections = split_by_headings(content)

    sections
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {section, idx} ->
      section_chunks =
        section.content
        |> split_large_section()
        |> Enum.with_index(0)

      Enum.flat_map(section_chunks, fn {chunk_content, sub_idx} ->
        if String.trim(chunk_content) == "" do
          []
        else
          chunk_index = idx * 100 + sub_idx
          content_hash = :crypto.hash(:sha256, chunk_content) |> Base.encode16(case: :lower)

          attrs = %{
            source_id: source_id,
            content: chunk_content,
            content_hash: content_hash,
            chunk_index: chunk_index,
            heading: section.heading,
            enrichment_status: "pending",
            metadata: %{path: path, name: name},
            tenant_id: tenant_id
          }

          case DocChunkStore.upsert_chunk(attrs) do
            {:ok, chunk, :new} ->
              Logger.debug("[Chunker] New chunk #{chunk.id} from #{name} (idx #{chunk_index})")
              Publisher.publish_chunk_ingested(chunk, %{name: name})
              sync_chunk_to_graph(source_id, name, path, chunk, section.heading, chunk_index)
              [chunk]

            {:ok, _chunk, :existing} ->
              Logger.debug("[Chunker] Existing chunk from #{name} (idx #{chunk_index}), skipping")
              []

            {:error, changeset} ->
              Logger.warning("[Chunker] Failed to store chunk: #{inspect(changeset.errors)}")
              []
          end
        end
      end)
    end)
    |> List.flatten()
  end

  @doc """
  Split a document into heading sections. Public for the tests; pure, no DB.
  """
  def split_by_headings(content) do
    lines = String.split(content, "\n")

    {sections, current} =
      Enum.reduce(lines, {[], %{heading: nil, content: ""}}, fn line,
                                                                {sections_acc, current_acc} ->
        if Regex.match?(~r/^[#]{1,6}\s+/, line) do
          heading = line |> String.replace(~r/^[#]{1,6}\s+/, "") |> String.trim()

          if current_acc.content == "" and is_nil(current_acc.heading) do
            {sections_acc, %{heading: heading, content: ""}}
          else
            {sections_acc ++ [current_acc], %{heading: heading, content: ""}}
          end
        else
          trimmed = String.trim(line)

          if trimmed == "" and current_acc.content == "" do
            {sections_acc, current_acc}
          else
            new_content =
              if current_acc.content == "",
                do: trimmed,
                else: current_acc.content <> "\n" <> trimmed

            {sections_acc, %{current_acc | content: new_content}}
          end
        end
      end)

    if current.content != "" or is_nil(current.heading) do
      sections ++ [current]
    else
      sections
    end
  end

  @doc """
  Split one heading section into chunks of at most #{@max_chunk_bytes} bytes.

  Public so the tests can drive the shipped code: this module's previous test file
  re-implemented these functions, so the copy and the original agreed with each other
  while both shipped a 39,279-byte chunk to an embedder with a 2,048-token ceiling.
  """
  def split_large_section(content) when byte_size(content) <= @max_chunk_bytes do
    [content]
  end

  def split_large_section(content) do
    paragraphs = String.split(content, ~r/\n\n+/)
    chunk_paragraphs(paragraphs, [], "")
  end

  defp chunk_paragraphs([], chunks, current), do: flush(chunks, current)

  defp chunk_paragraphs([para | rest], chunks, current) do
    candidate = if current == "", do: para, else: current <> "\n\n" <> para

    cond do
      byte_size(candidate) <= @max_chunk_bytes ->
        chunk_paragraphs(rest, chunks, candidate)

      byte_size(para) > @max_chunk_bytes ->
        # A paragraph that cannot fit in any chunk, whether or not one is in flight.
        # The old code only descended into it when `current` happened to be empty;
        # otherwise the oversized paragraph became the accumulator and shipped whole.
        {chunks, current} = chunk_sentences(split_by_sentence(para), chunks, current)
        chunk_paragraphs(rest, chunks, current)

      true ->
        chunk_paragraphs(rest, flush(chunks, current), para)
    end
  end

  # Just the sentence list: packing is chunk_sentences/3's job, and it now returns
  # both the finished chunks and the accumulator, so it cannot be piped here.
  defp split_by_sentence(text), do: String.split(text, ~r/(?<=[.!?])\s+/)

  defp chunk_sentences([], chunks, current), do: {chunks, current}

  defp chunk_sentences([sentence | rest], chunks, current) do
    candidate = if current == "", do: sentence, else: current <> " " <> sentence

    cond do
      byte_size(candidate) <= @max_chunk_bytes ->
        chunk_sentences(rest, chunks, candidate)

      byte_size(sentence) > @max_chunk_bytes ->
        # One "sentence" can be an entire markdown table: no blank line for the
        # paragraph split and no ". " for the sentence split, so it arrives here at
        # whatever the document is — 39,279 bytes in the internal_docs corpus, six
        # times the embedder's context. Slice it, keeping the last piece as the
        # accumulator so nothing is lost and no chunk starts half-empty.
        pieces = hard_split(sentence)
        {done, [last]} = Enum.split(pieces, -1)
        chunk_sentences(rest, flush(chunks, current) ++ done, last)

      true ->
        chunk_sentences(rest, flush(chunks, current), sentence)
    end
  end

  defp flush(chunks, ""), do: chunks
  defp flush(chunks, current), do: chunks ++ [current]

  # Last-resort slice for text with no usable break: the last newline that fits, else
  # the last space, else a grapheme-safe cut. The pieces concatenate back to the input
  # exactly, so a stray table row cannot silently disappear.
  defp hard_split(text) when byte_size(text) <= @max_chunk_bytes, do: [text]

  defp hard_split(text) do
    window = :binary.part(text, 0, @max_chunk_bytes)

    cut =
      case last_break(window, "\n") || last_break(window, " ") do
        nil -> grapheme_cut(window)
        at -> at + 1
      end

    <<head::binary-size(cut), tail::binary>> = text
    [head | hard_split(tail)]
  end

  # Only break at a separator that carries at least a quarter of a full chunk, so a
  # table does not degenerate into a chunk per row of a few bytes each.
  defp last_break(window, separator) do
    case :binary.matches(window, separator) do
      [] ->
        nil

      matches ->
        at = matches |> List.last() |> elem(0)
        if at >= div(byte_size(window), 4), do: at, else: nil
    end
  end

  # Cutting a byte sequence in the middle of a multi-byte character yields invalid
  # UTF-8, which the tokenizer would then reject at the far end.
  defp grapheme_cut(window) do
    size = byte_size(window)

    # A UTF-8 character is at most 4 bytes, so dropping 0..3 trailing bytes always
    # lands on a character boundary. Checking the prefix is what proves it.
    Enum.find_value(0..3, size, fn dropped ->
      limit = size - dropped
      if String.valid?(:binary.part(window, 0, limit)), do: limit
    end)
  end

  defp sync_chunk_to_graph(source_id, name, path, chunk, heading, chunk_index) do
    Task.start(fn ->
      DocGraph.upsert_doc_node(source_id, name, %{path: path})

      DocGraph.upsert_chunk_node(chunk.id, heading, %{
        chunk_index: chunk_index,
        path: path,
        name: name
      })

      DocGraph.create_relationship(source_id, chunk.id, "HAS_CHUNK", %{})
    end)
  end
end
