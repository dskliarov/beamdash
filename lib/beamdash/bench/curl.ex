defmodule Beamdash.Bench.Curl do
  @moduledoc """
  Reads a curl command into the fields of an HTTP step on the Bench page.

  The command is split the way a POSIX shell splits it: whitespace separates words, single and
  double quotes group them, a backslash escapes the next character, and a backslash at the end
  of a line continues the command. Options that change what is sent are read: the method, the
  URL, headers (including `-e` as Referer, `-r` as Range and `--oauth2-bearer`), data, JSON,
  basic auth, the user agent and cookies. Options that would need a file, a second request or a
  config file (`-F`, `-T`, `-G`, `-K`, data from `@file`) are reported rather than guessed.
  Other flags (`-s`, `-k`, `-L`, `--compressed`, ...) do not change the request and are ignored.
  """

  alias Beamdash.Bench

  @valued_flags ~w(-X --request -H --header -d --data --data-raw --data-binary --data-ascii
                   --json -u --user -A --user-agent -b --cookie --url --oauth2-bearer
                   -e --referer -r --range)
  # options whose value does not change the request: the value is skipped
  @skip_value ~w(-o --output -m --max-time -w --write-out --connect-timeout -x --proxy
                 -c --cookie-jar --retry --retry-delay --retry-max-time
                 --max-redirs --limit-rate --max-filesize -Y --speed-limit -y --speed-time
                 -U --proxy-user --cacert --cert --key --interface -E --resolve)
  @unsupported ~w(-F --form -T --upload-file --data-urlencode -G --get -K --config)
  @methods ~w(get head post put patch delete)

  @doc """
  The fields of an HTTP step that the command sets, as the Bench form stores them: `"method"`,
  `"url"`, `"headers"` (rows keyed by position) and `"body"`. `"media_type"` is set only when
  the body's type is one the form offers, so a Content-Type row the form cannot show stays a
  header.
  """
  @spec to_step(term()) :: {:ok, map()} | {:error, String.t()}
  def to_step(text) when is_binary(text) do
    if String.trim(text) == "" do
      {:error, "Paste a curl command first."}
    else
      with {:ok, command} <- parse(text), do: {:ok, fields(command)}
    end
  end

  def to_step(_text), do: {:error, "Paste a curl command first."}

  # --- the command, read into a map ---

  defp parse(text) do
    words = split(text, nil, []) |> drop_command() |> unattach()
    state = %{method: nil, url: nil, headers: [], data: [], json: nil, head: false, removed: []}
    read(words, state) |> finish()
  catch
    {:curl, message} -> {:error, message}
  end

  defp drop_command(["curl" | rest]), do: rest
  defp drop_command(words), do: words

  # -XPOST, -HX-A: 1, -d... are read as the flag and its value
  defp unattach([]), do: []

  # a value after a flag that takes one is kept as it is, even when it starts with a dash
  defp unattach([flag, value | rest]) when flag in @valued_flags or flag in @skip_value,
    do: [flag, value | unattach(rest)]

  defp unattach(["-" <> <<k, value::binary>> | rest]) when k in ~c"XHduAberb" and value != "",
    do: ["-" <> <<k>>, value | unattach(rest)]

  defp unattach([word | rest]), do: [word | unattach(rest)]

  defp read([], state), do: state

  defp read([flag | rest], state) when flag in ["-I", "--head"],
    do: read(rest, %{state | head: true})

  defp read([flag | _rest], _state) when flag in @unsupported,
    do: throw({:curl, "curl option #{flag} is not supported."})

  defp read([flag | rest], state) when flag in @valued_flags do
    case rest do
      [] -> throw({:curl, "curl option #{flag} needs a value."})
      [value | more] -> read(more, apply_option(state, flag, value))
    end
  end

  defp read([flag | rest], state) when flag in @skip_value,
    do: read(Enum.drop(rest, 1), state)

  # other flags (-s, -k, -L, --compressed, ...) do not change the request
  defp read(["-" <> _ | rest], state), do: read(rest, state)

  defp read([url | rest], state), do: read(rest, set_url(state, url))

  defp apply_option(state, flag, value) when flag in ["-X", "--request"],
    do: %{state | method: String.upcase(value)}

  # `-H 'Name:'` (a colon and nothing after it) removes the headers of that name, as curl does
  defp apply_option(state, flag, value) when flag in ["-H", "--header"] do
    case String.split(value, ":", parts: 2) do
      [name, content] ->
        if String.trim(content) == "",
          do: remove_header(state, String.trim(name)),
          else: add_header(state, header(value))

      _ ->
        add_header(state, header(value))
    end
  end

  defp apply_option(state, flag, value)
       when flag in ["-d", "--data", "--data-raw", "--data-binary", "--data-ascii"] do
    # --data-raw sends its value as it is, even one that starts with @; the others read a file
    if flag != "--data-raw", do: no_file!(value)
    %{state | data: state.data ++ [value]}
  end

  defp apply_option(state, "--json", value) do
    no_file!(value)
    %{state | json: value}
  end

  defp apply_option(state, flag, value) when flag in ["-u", "--user"],
    do: add_header(state, {"Authorization", "Basic " <> Base.encode64(value)})

  defp apply_option(state, flag, value) when flag in ["-A", "--user-agent"],
    do: add_header(state, {"User-Agent", value})

  defp apply_option(state, flag, value) when flag in ["-b", "--cookie"] do
    if String.contains?(value, "="),
      do: add_cookie(state, value),
      else: throw({:curl, "a cookie file (-b file) is not supported."})
  end

  defp apply_option(state, "--url", value), do: set_url(state, value)

  defp apply_option(state, flag, value) when flag in ["-e", "--referer"],
    do: add_header(state, {"Referer", value})

  defp apply_option(state, flag, value) when flag in ["-r", "--range"],
    do: add_header(state, {"Range", "bytes=" <> value})

  defp apply_option(state, "--oauth2-bearer", value),
    do: add_header(state, {"Authorization", "Bearer " <> value})

  defp set_url(%{url: nil} = state, url), do: %{state | url: url}
  defp set_url(_state, _url), do: throw({:curl, "only one URL is supported."})

  defp add_header(state, header), do: %{state | headers: state.headers ++ [header]}

  # the lower-cased name is kept, so a default that would add that header is not sent either
  defp remove_header(state, name) do
    name = String.downcase(name)

    %{
      state
      | headers: Enum.reject(state.headers, &(String.downcase(elem(&1, 0)) == name)),
        removed: [name | state.removed]
    }
  end

  # curl sends every -b as one Cookie header, joined with "; "
  defp add_cookie(state, value) do
    index = Enum.find_index(state.headers, fn {name, _} -> String.downcase(name) == "cookie" end)

    case index do
      nil ->
        add_header(state, {"Cookie", value})

      index ->
        {_, previous} = Enum.at(state.headers, index)
        headers = List.replace_at(state.headers, index, {"Cookie", previous <> "; " <> value})
        %{state | headers: headers}
    end
  end

  defp header(value) do
    case String.split(value, ":", parts: 2) do
      [name, content] -> {String.trim(name), String.trim(content)}
      # -H 'Name;' sends the header with an empty value
      [name] -> {name |> String.trim_trailing(";") |> String.trim(), ""}
    end
  end

  defp no_file!("@" <> _),
    do: throw({:curl, "data from a file (@file) is not supported."})

  defp no_file!(_value), do: :ok

  defp finish(%{url: nil}), do: {:error, "The curl command has no URL."}

  defp finish(state) do
    body = body(state)
    method = (state.method && String.downcase(state.method)) || default_method(state, body)

    # the form always has a media type for a body, so a body cannot go without one
    # a Content-Type removed and then set again by a later -H is sent, so only a removal that is
    # still in effect is refused
    if "content-type" in state.removed and body != nil and content_type(state.headers) == nil,
      do: throw({:curl, "removing Content-Type from a request with a body is not supported."})

    if method in @methods,
      do:
        {:ok,
         %{
           method: method,
           url: state.url,
           headers: state.headers,
           body: body,
           json: state.json,
           data: state.data,
           removed: state.removed
         }},
      else: {:error, "The method #{String.upcase(method)} is not supported."}
  end

  defp default_method(%{head: true}, _body), do: "head"
  defp default_method(_state, nil), do: "get"
  defp default_method(_state, _body), do: "post"

  defp body(%{json: json}) when is_binary(json), do: json
  defp body(%{data: []}), do: nil
  defp body(%{data: data}), do: Enum.join(data, "&")

  # --- the fields the form stores ---

  defp fields(%{method: method, url: url, headers: headers, body: body} = command) do
    # --json asks for a JSON answer too, unless a header already says what to accept, or the
    # command removed Accept with -H 'Accept:'
    headers =
      if command.json && "accept" not in command.removed &&
           !Enum.any?(headers, &(String.downcase(elem(&1, 0)) == "accept")),
         do: headers ++ [{"Accept", "application/json"}],
         else: headers

    declared = content_type(headers)

    media =
      declared ||
        cond do
          command.json -> "application/json"
          command.data != [] -> "application/x-www-form-urlencoded"
          true -> nil
        end

    known? = Enum.any?(Bench.media_types(), fn {value, _name} -> value == media end)
    body? = body != nil

    # the form shows a known media type as its select, so its Content-Type row is not repeated
    headers =
      if body? and known?,
        do: Enum.reject(headers, &content_type_row?/1),
        else: headers

    base = %{
      "method" => method,
      "url" => url,
      "headers" => rows(headers),
      "body" => body || ""
    }

    if body? and known?, do: Map.put(base, "media_type", media), else: base
  end

  defp content_type(headers) do
    case Enum.find(headers, &content_type_row?/1) do
      {_name, value} -> value |> String.split(";") |> hd() |> String.trim() |> String.downcase()
      nil -> nil
    end
  end

  defp content_type_row?({name, _value}), do: String.downcase(name) == "content-type"

  defp rows(headers) do
    headers
    |> Enum.with_index()
    |> Map.new(fn {{name, value}, i} ->
      {Integer.to_string(i), %{"name" => name, "value" => value}}
    end)
  end

  # --- the shell-like split ---

  defp split(<<>>, cur, acc), do: Enum.reverse(push(cur, acc))

  defp split(<<?\\, ?\n, rest::binary>>, cur, acc), do: split(rest, cur, acc)
  defp split(<<?\\, ?\r, ?\n, rest::binary>>, cur, acc), do: split(rest, cur, acc)
  defp split(<<?\\, c, rest::binary>>, cur, acc), do: split(rest, append(cur, <<c>>), acc)

  defp split(<<c, rest::binary>>, cur, acc) when c in [?\s, ?\t, ?\n, ?\r],
    do: split(rest, nil, push(cur, acc))

  defp split(<<?$, ?', rest::binary>>, cur, acc), do: ansi(rest, cur || "", acc)
  defp split(<<?', rest::binary>>, cur, acc), do: single(rest, cur || "", acc)
  defp split(<<?", rest::binary>>, cur, acc), do: double(rest, cur || "", acc)
  defp split(<<c, rest::binary>>, cur, acc), do: split(rest, append(cur, <<c>>), acc)

  defp single(<<?', rest::binary>>, cur, acc), do: split(rest, cur, acc)
  defp single(<<c, rest::binary>>, cur, acc), do: single(rest, cur <> <<c>>, acc)
  defp single(<<>>, _cur, _acc), do: throw({:curl, "a single quote is not closed."})

  defp double(<<?", rest::binary>>, cur, acc), do: split(rest, cur, acc)
  defp double(<<?\\, ?\n, rest::binary>>, cur, acc), do: double(rest, cur, acc)

  defp double(<<?\\, c, rest::binary>>, cur, acc) when c in [?", ?\\, ?$, ?`],
    do: double(rest, cur <> <<c>>, acc)

  defp double(<<c, rest::binary>>, cur, acc), do: double(rest, cur <> <<c>>, acc)
  defp double(<<>>, _cur, _acc), do: throw({:curl, "a double quote is not closed."})

  # $'...' (bash ANSI-C quoting, which browsers' "Copy as cURL" uses): the common escapes expand
  @ansi_escapes %{
    ?n => "\n",
    ?t => "\t",
    ?r => "\r",
    ?\\ => "\\",
    ?' => "'",
    ?" => "\"",
    ?a => <<7>>,
    ?b => <<8>>,
    ?e => <<27>>,
    ?f => <<12>>,
    ?v => <<11>>
  }

  defp ansi(<<?', rest::binary>>, cur, acc), do: split(rest, cur, acc)

  defp ansi(<<?\\, c, rest::binary>>, cur, acc) when is_map_key(@ansi_escapes, c),
    do: ansi(rest, cur <> Map.fetch!(@ansi_escapes, c), acc)

  # \xHH and octal \NNN are bytes; \uHHHH and \UHHHHHHHH are characters. A backslash that
  # starts none of these is kept, as bash keeps it.
  defp ansi(<<?\\, rest::binary>>, cur, acc) do
    case ansi_code(rest) do
      {:ok, text, rest} -> ansi(rest, cur <> text, acc)
      :error -> ansi(rest, cur <> "\\", acc)
    end
  end

  defp ansi(<<c, rest::binary>>, cur, acc), do: ansi(rest, cur <> <<c>>, acc)
  defp ansi(<<>>, _cur, _acc), do: throw({:curl, "a $' quote is not closed."})

  # the digits are matched by a pattern first, so a sign or other character is never read as a digit
  defp ansi_code(<<?x, rest::binary>>), do: numeric(rest, ~r/\A[0-9a-fA-F]{1,2}/, 16, &byte/3)
  defp ansi_code(<<?u, rest::binary>>), do: numeric(rest, ~r/\A[0-9a-fA-F]{4}/, 16, &character/3)
  defp ansi_code(<<?U, rest::binary>>), do: numeric(rest, ~r/\A[0-9a-fA-F]{8}/, 16, &character/3)

  defp ansi_code(<<d, _::binary>> = input) when d in ?0..?7,
    do: numeric(input, ~r/\A[0-7]{1,3}/, 8, &byte/3)

  defp ansi_code(_input), do: :error

  defp numeric(input, pattern, base, convert) do
    case Regex.run(pattern, input) do
      [digits] ->
        rest = binary_part(input, byte_size(digits), byte_size(input) - byte_size(digits))
        convert.(digits, base, rest)

      nil ->
        :error
    end
  end

  defp byte(digits, base, rest), do: {:ok, <<String.to_integer(digits, base)::8>>, rest}

  defp character(digits, base, rest) do
    n = String.to_integer(digits, base)

    if n <= 0x10FFFF and n not in 0xD800..0xDFFF,
      do: {:ok, <<n::utf8>>, rest},
      else: :error
  end

  defp append(nil, text), do: text
  defp append(cur, text), do: cur <> text

  defp push(nil, acc), do: acc
  defp push(cur, acc), do: [cur | acc]
end
