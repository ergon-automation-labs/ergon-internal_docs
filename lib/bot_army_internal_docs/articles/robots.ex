defmodule BotArmyInternalDocs.Articles.Robots do
  @moduledoc """
  What a site's robots.txt says this fetcher may request.

  The group read is ours by name (`article-reader`) if the file has one, else `*`.
  Within it the longest matching rule wins and `Allow` beats `Disallow` on a tie, as in
  RFC 9309. `*` matches any run of characters and a trailing `$` anchors the end.
  A `Crawl-delay` is returned so the fetcher can pace itself to it.

  `policy/2` turns the HTTP answer for `/robots.txt` into what to do:

    * 2xx — parse it
    * 4xx — no robots.txt: everything is allowed
    * 5xx, a timeout or a transport error — `:unknown`: the site may be disallowing
      everything, so nothing is requested from it this round
  """

  @agent "article-reader"

  @type rules :: %{rules: [{:allow | :disallow, String.t()}], crawl_delay: number() | nil}

  @spec agent() :: String.t()
  def agent, do: @agent

  @spec policy({:ok, integer(), String.t()} | {:error, term()}, keyword()) ::
          {:ok, rules()} | :unknown
  def policy(response, _opts \\ [])
  def policy({:ok, status, body}, _opts) when status in 200..299, do: {:ok, parse(body)}
  def policy({:ok, status, _body}, _opts) when status in 400..499, do: {:ok, allow_all()}
  def policy(_other, _opts), do: :unknown

  @spec allow_all() :: rules()
  def allow_all, do: %{rules: [], crawl_delay: nil}

  @spec parse(String.t()) :: rules()
  def parse(body) when is_binary(body) do
    groups =
      body
      |> String.split(~r/\r?\n/)
      |> Enum.map(&clean_line/1)
      |> Enum.reject(&(&1 == nil))
      |> group_lines()

    ours = Enum.find(groups, &(@agent in &1.agents)) || Enum.find(groups, &("*" in &1.agents))

    case ours do
      nil -> allow_all()
      group -> %{rules: Enum.reverse(group.rules), crawl_delay: group.crawl_delay}
    end
  end

  def parse(_other), do: allow_all()

  @doc "May `path` (with its query) be requested under `rules`?"
  @spec allowed?(rules(), String.t()) :: boolean()
  def allowed?(%{rules: rules}, path) do
    matching =
      for {kind, pattern} <- rules, pattern != "", matches?(pattern, path), do: {kind, pattern}

    case Enum.max_by(matching, fn {kind, p} -> {String.length(p), kind == :allow} end, fn ->
           nil
         end) do
      nil -> true
      {kind, _} -> kind == :allow
    end
  end

  # An empty Disallow means "nothing is disallowed", so it is dropped from the rules above.
  defp matches?(pattern, path) do
    {anchored, pattern} =
      if String.ends_with?(pattern, "$"),
        do: {true, String.slice(pattern, 0..-2//1)},
        else: {false, pattern}

    regex =
      pattern
      |> String.split("*")
      |> Enum.map_join(".*", &Regex.escape/1)
      |> then(&("^" <> &1 <> if(anchored, do: "$", else: "")))
      |> Regex.compile!()

    Regex.match?(regex, path)
  end

  defp clean_line(line) do
    line = line |> String.replace(~r/#.*$/, "") |> String.trim()

    case String.split(line, ":", parts: 2) do
      [key, value] when key != "" -> {String.downcase(String.trim(key)), String.trim(value)}
      _ -> nil
    end
  end

  # A group is one or more consecutive User-agent lines followed by its rules.
  defp group_lines(lines) do
    {groups, current, _collecting} =
      Enum.reduce(lines, {[], nil, false}, fn
        {"user-agent", agent}, {groups, current, true} ->
          {groups, %{current | agents: [String.downcase(agent) | current.agents]}, true}

        {"user-agent", agent}, {groups, current, false} ->
          {push(groups, current),
           %{agents: [String.downcase(agent)], rules: [], crawl_delay: nil}, true}

        {_key, _value}, {groups, nil, _} ->
          {groups, nil, false}

        {"allow", value}, {groups, current, _} ->
          {groups, %{current | rules: [{:allow, value} | current.rules]}, false}

        {"disallow", value}, {groups, current, _} ->
          {groups, %{current | rules: [{:disallow, value} | current.rules]}, false}

        {"crawl-delay", value}, {groups, current, _} ->
          {groups, %{current | crawl_delay: delay(value)}, false}

        _other, acc ->
          acc
      end)

    groups |> push(current) |> Enum.reverse()
  end

  defp push(groups, nil), do: groups
  defp push(groups, group), do: [group | groups]

  defp delay(value) do
    case Float.parse(value) do
      {n, _} when n >= 0 -> n
      _ -> nil
    end
  end
end
