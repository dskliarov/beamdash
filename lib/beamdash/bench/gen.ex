defmodule Beamdash.Bench.Gen do
  @moduledoc """
  Input generators for bench steps, in the style of property-based testing:
  a value written as a generator is drawn again for every call, so each call
  sends different input. A generator is a JSON object with one key:

      {"$int": [1, 100]}        an integer from 1 to 100, both ends included
      {"$float": [0.0, 1.0]}    a float in the range
      {"$bool": true}           true or false
      {"$uuid": true}           a random UUID (version 4)
      {"$string": 8}            8 random letters and digits; [4, 12] for a length range
      {"$choice": ["a", "b"]}   one of the listed values
      {"$env": "API_TOKEN"}     the value of an environment variable, read at each call

  A generator can sit anywhere in a list or an object, so
  `{"id": {"$int": [1, 9]}, "tag": {"$choice": ["x", "y"]}}` is a new object
  on every call. Values come from `:rand`, not from a seed, so two runs differ.
  """

  @names ~w($int $float $bool $uuid $string $choice $env)
  # an environment variable's name, as a shell reads it
  @env_name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @chars ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
  # longest string a generator may draw: a step draws it on every call, on up to 50 workers
  @max_string 10_000

  @doc "Whether `term` holds a generator anywhere."
  def dynamic?(%{} = map) do
    dollar_key?(map) or Enum.any?(Map.values(map), &dynamic?/1)
  end

  def dynamic?(list) when is_list(list), do: Enum.any?(list, &dynamic?/1)
  def dynamic?(_term), do: false

  @doc "Draws a value for every generator in `term`; other values are kept as they are."
  def generate(%{} = map) do
    if generator?(map) do
      [{name, arg}] = Map.to_list(map)
      draw(name, arg)
    else
      Map.new(map, fn {key, value} -> {key, generate(value)} end)
    end
  end

  def generate(list) when is_list(list), do: Enum.map(list, &generate/1)
  def generate(term), do: term

  @doc """
  Splits text, such as an HTTP URL, into literal strings and generators.
  A placeholder `{{$name:args}}` is the generator for that name, with its
  arguments written inline: `{{$int:1,9}}`, `{{$float:0,1}}`, `{{$bool}}`,
  `{{$uuid}}`, `{{$string:8}}` or `{{$string:4,12}}`, `{{$choice:a,b,c}}`, and
  `{{$env:NAME}}`, the value of the environment variable NAME. A saved scenario keeps the
  name, so a secret is never stored in it.
  Returns `{:ok, parts}` or `{:error, message}`.
  """
  def template(text) when is_binary(text) do
    text_split_pattern()
    |> Regex.split(text, include_captures: true, trim: true)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, acc} ->
      case placeholder(part) do
        :literal -> {:cont, {:ok, [part | acc]}}
        {:ok, term} -> {:cont, {:ok, [term | acc]}}
        {:error, message} -> {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, Enum.reverse(parts)}
      error -> error
    end
  end

  defp text_split_pattern, do: ~r/\{\{.*?\}\}/s

  defp placeholder("{{" <> _ = part) do
    if String.ends_with?(part, "}}") do
      inner = part |> String.slice(2..-3//1) |> String.trim()

      # braces inside a placeholder's arguments are a typo, as in "{{$choice:{a}}}"
      if String.contains?(inner, ["{", "}"]),
        do: stray_braces(part),
        else: inline_term(inner, part)
    else
      stray_braces(part)
    end
  end

  # Text outside a placeholder may not hold a doubled brace: a typo such as an unclosed
  # "{{$int:1,9" would otherwise be sent as it is, on every call. A single brace is text,
  # as in a path such as "/users/{id}".
  defp placeholder(part) do
    if String.contains?(part, ["{{", "}}"]), do: stray_braces(part), else: :literal
  end

  defp stray_braces(part) do
    {:error, "the text #{inspect(part)} has braces outside a complete {{$name:args}} placeholder"}
  end

  defp inline_term(inner, part) do
    {name, args} =
      case String.split(inner, ":", parts: 2) do
        [name] -> {name, []}
        [name, args] -> {name, String.split(args, ",")}
      end

    bad = fn reason -> {:error, "the placeholder #{part}: #{reason}"} end

    if String.starts_with?(name, "$") do
      case inline_args(name, args) do
        {:ok, value} ->
          try do
            {:ok, validate!(%{name => value})}
          rescue
            e in ArgumentError -> bad.(Exception.message(e))
          end

        :error ->
          bad.("has bad arguments, or is not a known generator")
      end
    else
      bad.("must start with a generator name, such as {{$int:1,9}}")
    end
  end

  defp inline_args(name, []) when name in ["$bool", "$uuid"], do: {:ok, true}
  defp inline_args(name, _) when name in ["$bool", "$uuid"], do: :error
  defp inline_args("$int", [_, _] = two), do: numbers(two, &Integer.parse/1)
  defp inline_args("$float", [_, _] = two), do: numbers(two, &number/1)

  defp inline_args("$string", [n]), do: numbers([n], &Integer.parse/1) |> single()
  defp inline_args("$string", [_, _] = two), do: numbers(two, &Integer.parse/1)

  defp inline_args("$env", [name]), do: if(name =~ @env_name, do: {:ok, name}, else: :error)

  defp inline_args("$choice", [_ | _] = values) do
    values = Enum.map(values, &String.trim/1)
    if Enum.all?(values, &(&1 != "")), do: {:ok, values}, else: :error
  end

  defp inline_args(_name, _args), do: :error

  # every value must parse completely, so "1x" is refused
  defp numbers(values, parser) do
    parsed = Enum.map(values, &parser.(String.trim(&1)))

    if Enum.all?(parsed, &match?({_, ""}, &1)),
      do: {:ok, Enum.map(parsed, fn {n, ""} -> n end)},
      else: :error
  end

  defp single({:ok, [n]}), do: {:ok, n}
  defp single(_), do: :error

  defp number(text) do
    case Integer.parse(text) do
      {n, ""} -> {n, ""}
      _ -> Float.parse(text)
    end
  end

  @doc """
  Checks every generator in `term` and returns `term`. Raises `ArgumentError`
  with a sentence for the user when one is unknown or has bad arguments.
  """
  def validate!(%{} = map) do
    case Map.to_list(map) do
      [{"$" <> _ = name, arg}] when name in @names -> check!(name, arg)
      [{"$" <> _ = name, _arg}] -> raise ArgumentError, "unknown generator #{name}"
      _ -> :ok
    end

    for {_key, value} <- map, do: validate!(value)
    map
  end

  def validate!(list) when is_list(list) do
    Enum.each(list, &validate!/1)
    list
  end

  def validate!(term), do: term

  # A single "$" key is a generator, known or not: an unknown one is refused by
  # validate!/1 rather than sent as a literal.
  defp dollar_key?(map) do
    case Map.to_list(map) do
      [{"$" <> _, _}] -> true
      _ -> false
    end
  end

  defp generator?(map) do
    case Map.to_list(map) do
      [{name, _arg}] -> name in @names
      _ -> false
    end
  end

  defp draw("$int", [lo, hi]), do: lo + :rand.uniform(hi - lo + 1) - 1
  defp draw("$float", [lo, hi]), do: lo + :rand.uniform() * (hi - lo)
  defp draw("$bool", true), do: :rand.uniform(2) == 1
  defp draw("$uuid", true), do: uuid()
  defp draw("$string", n) when is_integer(n), do: random_string(n)
  defp draw("$string", [lo, hi]), do: random_string(lo + :rand.uniform(hi - lo + 1) - 1)

  defp draw("$env", name) do
    case System.get_env(name) do
      nil -> raise ArgumentError, "the environment variable #{name} is not set"
      value -> value
    end
  end

  defp draw("$choice", values), do: generate(Enum.at(values, :rand.uniform(length(values)) - 1))

  defp random_string(n), do: Enum.map_join(1..n//1, fn _ -> <<Enum.random(@chars)>> end)

  defp uuid do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    Enum.map_join(
      [{a, 8}, {b, 4}, {c, 4}, {d, 4}, {e, 12}],
      "-",
      fn {part, width} -> String.pad_leading(Integer.to_string(part, 16), width, "0") end
    )
    |> String.downcase()
  end

  defp check!("$int", [lo, hi]) when is_integer(lo) and is_integer(hi) and lo <= hi, do: :ok
  defp check!("$int", _), do: bad!("$int", "needs [low, high] integers, low not above high")

  defp check!("$float", [lo, hi]) when is_number(lo) and is_number(hi) and lo <= hi, do: :ok
  defp check!("$float", _), do: bad!("$float", "needs [low, high] numbers, low not above high")

  defp check!("$bool", true), do: :ok
  defp check!("$uuid", true), do: :ok
  defp check!("$bool", _), do: bad!("$bool", "takes true")
  defp check!("$uuid", _), do: bad!("$uuid", "takes true")

  defp check!("$string", n) when is_integer(n) and n >= 1 and n <= @max_string, do: :ok

  defp check!("$string", [lo, hi])
       when is_integer(lo) and is_integer(hi) and lo >= 1 and lo <= hi and hi <= @max_string,
       do: :ok

  defp check!("$string", _),
    do:
      bad!(
        "$string",
        "needs a length, or [min, max] lengths, from 1 to #{@max_string}"
      )

  defp check!("$env", name) when is_binary(name) do
    if name =~ @env_name, do: :ok, else: bad!("$env", "needs an environment variable name")
  end

  defp check!("$env", _), do: bad!("$env", "needs an environment variable name")

  defp check!("$choice", [_ | _]), do: :ok
  defp check!("$choice", _), do: bad!("$choice", "needs a non-empty list of values")

  defp bad!(name, message),
    do: raise(ArgumentError, "the generator #{name} #{message}")
end
