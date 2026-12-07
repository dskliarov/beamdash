defmodule Beamdash.Bench.CurlTest do
  use ExUnit.Case, async: true

  alias Beamdash.Bench.Curl

  test "a plain GET takes the URL and no body" do
    assert {:ok,
            %{
              "method" => "get",
              "url" => "http://127.0.0.1:4000/health",
              "headers" => %{},
              "body" => ""
            } = step} =
             Curl.to_step("curl http://127.0.0.1:4000/health")

    refute Map.has_key?(step, "media_type")
  end

  test "a multi-line POST reads the method, quoted headers and the JSON body" do
    command =
      ~S"""
      curl -X POST 'http://127.0.0.1:4000/items' \
        -H 'Content-Type: application/json' \
        -H "X-Trace: a \"b\"" \
        -d '{"name": "x"}'
      """

    assert {:ok, step} = Curl.to_step(command)

    assert %{
             "method" => "post",
             "url" => "http://127.0.0.1:4000/items",
             "body" => ~s({"name": "x"}),
             "media_type" => "application/json",
             "headers" => %{"0" => %{"name" => "X-Trace", "value" => ~s(a "b")}}
           } = step
  end

  test "several -d values join with & and default to form-encoded" do
    assert {:ok, step} = Curl.to_step("curl -d a=1 -d b=2 http://x/form")

    assert %{
             "method" => "post",
             "body" => "a=1&b=2",
             "media_type" => "application/x-www-form-urlencoded"
           } =
             step
  end

  test "--json sends the JSON body with its media type" do
    assert {:ok, %{"method" => "post", "body" => ~s({"a":1}), "media_type" => "application/json"}} =
             Curl.to_step("curl --json '{\"a\":1}' http://x/json")
  end

  test "-I is a HEAD request, and attached short values read the same" do
    assert {:ok, %{"method" => "head", "body" => ""}} = Curl.to_step("curl -I http://x/")
    assert {:ok, %{"method" => "put", "body" => "y"}} = Curl.to_step("curl -XPUT http://x/ -d y")
  end

  test "-u becomes a basic Authorization header" do
    assert {:ok, %{"headers" => %{"0" => %{"name" => "Authorization", "value" => value}}}} =
             Curl.to_step("curl -u alice:secret http://x/")

    assert value == "Basic " <> Base.encode64("alice:secret")
  end

  test "a value that starts with a dash is kept whole, not read as a flag" do
    assert {:ok, %{"method" => "post", "body" => "-Xyz"}} =
             Curl.to_step("curl -d '-Xyz' http://x/")
  end

  test "a Content-Type the form cannot show stays a header" do
    assert {:ok, step} =
             Curl.to_step("curl -X POST http://x/ -H 'Content-Type: text/html' -d '<p>'")

    refute Map.has_key?(step, "media_type")
    assert %{"0" => %{"name" => "Content-Type", "value" => "text/html"}} = step["headers"]
  end

  test "flags that do not change the request are ignored, and their values skipped" do
    assert {:ok, %{"method" => "get", "url" => "http://x/"}} =
             Curl.to_step("curl -sSLk -o out.txt --compressed http://x/")
  end

  test "value-taking flags that do not change the request are skipped, not read as the URL" do
    assert {:ok, %{"url" => "http://x/", "method" => "get"}} =
             Curl.to_step("curl --max-redirs 3 --limit-rate 1k -m 5 http://x/")
  end

  test "attached values of -e and -r are read, not dropped" do
    assert {:ok, %{"headers" => headers}} = Curl.to_step("curl -ehttp://ref/ -r0-99 http://x/")
    assert %{"0" => %{"name" => "Referer", "value" => "http://ref/"}} = headers
    assert %{"1" => %{"name" => "Range", "value" => "bytes=0-99"}} = headers
  end

  test "-e and -r become their headers, since they change the request" do
    assert {:ok, %{"headers" => headers}} = Curl.to_step("curl -e http://ref/ -r 0-9 http://x/")
    assert %{"0" => %{"name" => "Referer", "value" => "http://ref/"}} = headers
    assert %{"1" => %{"name" => "Range", "value" => "bytes=0-9"}} = headers
  end

  test "repeated -b values are one Cookie header, joined with a semicolon" do
    assert {:ok, %{"headers" => headers}} = Curl.to_step("curl -b a=1 -b b=2 http://x/")
    assert [%{"name" => "Cookie", "value" => "a=1; b=2"}] = Map.values(headers)
  end

  test "--json asks for a JSON answer, unless a header already says what to accept" do
    assert {:ok, %{"headers" => %{"0" => %{"name" => "Accept", "value" => "application/json"}}}} =
             Curl.to_step("curl --json '{}' http://x/")

    assert {:ok, %{"headers" => headers}} =
             Curl.to_step("curl --json '{}' -H 'accept: text/plain' http://x/")

    assert [%{"name" => "accept", "value" => "text/plain"}] = Map.values(headers)
  end

  test "a header removed with -H 'Name:' is not put back by a default" do
    assert {:ok, %{"headers" => headers} = step} =
             Curl.to_step("curl --json '{}' -H 'Accept:' http://x/")

    assert headers == %{}
    assert step["media_type"] == "application/json"

    # a body always has a media type in the form, so removing Content-Type with one is refused
    assert {:error, _} = Curl.to_step("curl --json '{}' -H 'Content-Type:' http://x/")
  end

  test "-H 'Name:' removes the headers of that name, and -H 'Name;' sends an empty one" do
    assert {:ok, %{"headers" => headers}} =
             Curl.to_step("curl -H 'X-Trace: a' -H 'x-trace:' -H 'Other: b' http://x/")

    assert [%{"name" => "Other", "value" => "b"}] = Map.values(headers)

    assert {:ok, %{"headers" => empty}} = Curl.to_step("curl -H 'X-Empty;' http://x/")
    assert [%{"name" => "X-Empty", "value" => ""}] = Map.values(empty)
  end

  test "removing Content-Type from a request with a body is reported, not guessed" do
    assert {:error, "removing Content-Type from a request with a body is not supported."} =
             Curl.to_step("curl -d 'a=b' -H 'Content-Type:' http://x/")

    # set again after the removal, it is sent, as curl sends it
    assert {:ok, %{"media_type" => "text/plain"}} =
             Curl.to_step("curl -H 'Content-Type:' -H 'Content-Type: text/plain' -d x http://x/")
  end

  test "-K reads a config file that can hold the request, so it is reported" do
    assert {:error, "curl option -K is not supported."} = Curl.to_step("curl -K conf http://x/")
  end

  test "a value after a skipped flag that starts with a dash is kept as the value" do
    assert {:ok, %{"url" => "http://x/"}} = Curl.to_step("curl -o -Hx http://x/")
  end

  test "--oauth2-bearer becomes a Bearer Authorization header" do
    assert {:ok, %{"headers" => %{"0" => %{"name" => "Authorization", "value" => "Bearer abc"}}}} =
             Curl.to_step("curl --oauth2-bearer abc http://x/")
  end

  test "--data-raw sends a value that starts with @ as it is" do
    assert {:ok, %{"method" => "post", "body" => "@handle=foo"}} =
             Curl.to_step("curl --data-raw '@handle=foo' http://x/")
  end

  test "options that need a file or a second request are reported" do
    assert {:error, "curl option -F is not supported."} = Curl.to_step("curl -F a=1 http://x/")

    assert {:error, "data from a file (@file) is not supported."} =
             Curl.to_step("curl -d @body.json http://x/")
  end

  test "an unclosed quote, a missing URL and an unknown method are reported" do
    assert {:error, "a single quote is not closed."} = Curl.to_step("curl 'http://x/")
    assert {:error, "a double quote is not closed."} = Curl.to_step(~s(curl "http://x/))
    assert {:error, "The curl command has no URL."} = Curl.to_step("curl -X GET")

    assert {:error, "The method CONNECT is not supported."} =
             Curl.to_step("curl -X CONNECT http://x/")
  end

  test "an empty or non-text command asks for one" do
    assert {:error, "Paste a curl command first."} = Curl.to_step("  ")
    assert {:error, "Paste a curl command first."} = Curl.to_step(nil)
  end

  test "$'...' quoting expands its escapes, as browsers' Copy as cURL writes them" do
    command = "curl --data-raw $'{\"a\":\"x\\ny\"}' http://x/ingest"
    assert {:ok, %{"method" => "post", "body" => body}} = Curl.to_step(command)
    assert body == ~s({"a":"x\ny"})
  end

  test "$'...' quoting reads \\x, \\u and octal escapes, and keeps an unknown backslash" do
    assert {:ok, %{"body" => body}} = Curl.to_step("curl -d $'a\\x41\\u00e9\\101' http://x/")
    assert body == "aAéA"

    assert {:ok, %{"body" => ~S(a\q)}} = Curl.to_step("curl -d $'a\\q' http://x/")

    # a sign is not a digit, and one hex digit is a byte
    assert {:ok, %{"body" => ~S(\x+F)}} = Curl.to_step("curl -d $'\\x+F' http://x/")
    assert {:ok, %{"body" => <<10, ?/>>}} = Curl.to_step("curl -d $'\\xA/' http://x/")
  end

  test "an unclosed $' quote is reported" do
    assert {:error, "a $' quote is not closed."} = Curl.to_step("curl $'http://x/")
  end
end
