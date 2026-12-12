defmodule Alchemsh.ParsersTest do
  use ExUnit.Case, async: true

  alias Alchemsh.Parsers
  alias Alchemsh.Result

  describe "hexdump/2" do
    test "formats canonical 16-byte lines with 8+8 split and ASCII column" do
      data = <<"Hello, World!\n", 0x00, 0x01, 0x7F, 0xFF>>

      expected =
        Enum.join(
          [
            "00000000  48 65 6c 6c 6f 2c 20 57  6f 72 6c 64 21 0a 00 01  |Hello, World!...|",
            "00000010  7f ff                                             |..|"
          ],
          "\n"
        )

      assert Parsers.hexdump(data) == expected
    end

    test "renders non-printable bytes (< 32 or > 126) as dots and keeps printable ASCII" do
      data = <<0x00, 0x1F, 0x20, ?A, ?~, 0x7F, 0x80, 0xFE>>
      output = Parsers.hexdump(data)

      assert output ==
               "00000000  00 1f 20 41 7e 7f 80 fe                           |.. A~...|"
    end

    test "truncates by limit and appends remaining byte count notice" do
      data = :binary.copy(<<0x41>>, 20)

      expected =
        Enum.join(
          [
            "00000000  41 41 41 41 41 41 41 41  41 41 41 41 41 41 41 41  |AAAAAAAAAAAAAAAA|",
            "... (4 more bytes)"
          ],
          "\n"
        )

      assert Parsers.hexdump(data, limit: 16) == expected
    end

    test "supports limit: :infinity and custom width" do
      data = :binary.copy(<<0x61>>, 600)
      full = Parsers.hexdump(data, limit: :infinity)
      refute String.contains?(full, "more bytes")
      assert String.contains?(full, "00000250")

      narrow = Parsers.hexdump("ABCDEFGH", width: 8)
      assert narrow == "00000000  41 42 43 44  45 46 47 48  |ABCDEFGH|"
    end

    test "returns empty string for empty binary and accepts Result struct" do
      assert Parsers.hexdump(<<>>) == ""
      assert Parsers.hexdump(%Result{out: nil}) == ""

      assert Parsers.hexdump(%Result{out: "hi"}) ==
               "00000000  68 69                                             |hi|"
    end
  end

  describe "jsonl/1" do
    test "parses multiple JSON objects and skips blank and whitespace lines" do
      input = """
      {"id": 1, "name": "alice"}

         
      {"id": 2, "tags": ["a", "b"]}
      [1, 2, 3]
      """

      assert Parsers.jsonl(input) == [
               %{"id" => 1, "name" => "alice"},
               %{"id" => 2, "tags" => ["a", "b"]},
               [1, 2, 3]
             ]
    end

    test "accepts Alchemsh.Result struct and empty input" do
      res = %Result{status: 0, out: "{\"ok\":true}\r\n\r\n{\"ok\":false}\r\n"}
      assert Parsers.jsonl(res) == [%{"ok" => true}, %{"ok" => false}]
      assert Parsers.jsonl(%Result{out: nil}) == []
      assert Parsers.jsonl("") == []
    end
  end

  describe "csv/2" do
    test "parses CSV with headers by default" do
      input = "name,role,age\nalice,admin,30\nbob,user,25\n"

      assert Parsers.csv(input) == [
               %{"name" => "alice", "role" => "admin", "age" => "30"},
               %{"name" => "bob", "role" => "user", "age" => "25"}
             ]
    end

    test "parses CSV without headers when headers: false" do
      input = "a,b,c\n1,2,3\n"
      assert Parsers.csv(input, headers: false) == [["a", "b", "c"], ["1", "2", "3"]]
    end

    test "handles quoted commas, embedded newlines, escaped double quotes, and CRLF" do
      input =
        "name,bio,quote\r\n" <>
          "\"Smith, Jane\",\"line 1\r\nline 2\",\"She said \"\"hello\"\"\"\r\n" <>
          "\"Plain\",\"multi\nline\",\"\"\"quoted\"\"\"\r\n"

      assert Parsers.csv(input) == [
               %{
                 "name" => "Smith, Jane",
                 "bio" => "line 1\r\nline 2",
                 "quote" => "She said \"hello\""
               },
               %{
                 "name" => "Plain",
                 "bio" => "multi\nline",
                 "quote" => "\"quoted\""
               }
             ]
    end

    test "supports custom delimiter such as tab for TSV and empty fields" do
      tsv = "host\tport\tnote\nweb1\t80\t\nweb2\t443\t\"a\tb\"\n"

      assert Parsers.csv(tsv, delimiter: "\t") == [
               %{"host" => "web1", "port" => "80", "note" => ""},
               %{"host" => "web2", "port" => "443", "note" => "a\tb"}
             ]
    end

    test "accepts Alchemsh.Result and handles empty input" do
      res = %Result{out: "k,v\nx,1\n"}
      assert Parsers.csv(res) == [%{"k" => "x", "v" => "1"}]
      assert Parsers.csv("") == []
      assert Parsers.csv(%Result{out: nil}) == []
    end
  end

  describe "kv/2" do
    test "parses KEY=VALUE and Key: Value with comments, blank lines, and quoted values" do
      input = """
      # Environment config
      APP_NAME="alchemsh"
      MODE='prod'

      URL=https://example.com:8080/path
      # Header-style lines
      Content-Type: application/json
      Set-Cookie: session=abc123
      UNMATCHED="keep'
      """

      assert Parsers.kv(input) == %{
               "APP_NAME" => "alchemsh",
               "MODE" => "prod",
               "URL" => "https://example.com:8080/path",
               "Content-Type" => "application/json",
               "Set-Cookie" => "session=abc123",
               "UNMATCHED" => "\"keep'"
             }
    end

    test "supports explicit separator option and Alchemsh.Result" do
      res = %Result{out: "a: b=c\nd=e\n"}
      assert Parsers.kv(res, sep: ":") == %{"a" => "b=c"}
      assert Parsers.kv(res, sep: "=") == %{"a: b" => "c", "d" => "e"}
      assert Parsers.kv(%Result{out: nil}) == %{}
    end
  end

  describe "regex_table/2" do
    test "collects named capture maps and ignores non-matching and empty lines" do
      input = """
      # header line
      root:x:0:0:root:/root:/bin/bash

      nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
      """

      regex = ~r/^(?<user>[^:]+):x:(?<uid>\d+):(?<gid>\d+):/

      assert Parsers.regex_table(input, regex) == [
               %{"user" => "root", "uid" => "0", "gid" => "0"},
               %{"user" => "nobody", "uid" => "65534", "gid" => "65534"}
             ]
    end

    test "collects positional capture lists and accepts Alchemsh.Result" do
      res = %Result{
        out: """
        GET /index.html 200
        ignored line
        POST /api/items 201
        """
      }

      regex = ~r/^(GET|POST)\s+(\S+)\s+(\d+)$/

      assert Parsers.regex_table(res, regex) == [
               ["GET", "/index.html", "200"],
               ["POST", "/api/items", "201"]
             ]

      assert Parsers.regex_table(%Result{out: nil}, regex) == []
    end
  end

  describe "cols/2" do
    test "parses ps-style tables preserving spaces in the final column" do
      input = """
      USER       PID %CPU %MEM COMMAND
      root         1  0.0  0.1 /sbin/init --splash
      alice      420 12.5  3.4 python3 -m http.server 8000
      """

      assert Parsers.cols(input) == [
               %{
                 "USER" => "root",
                 "PID" => "1",
                 "%CPU" => "0.0",
                 "%MEM" => "0.1",
                 "COMMAND" => "/sbin/init --splash"
               },
               %{
                 "USER" => "alice",
                 "PID" => "420",
                 "%CPU" => "12.5",
                 "%MEM" => "3.4",
                 "COMMAND" => "python3 -m http.server 8000"
               }
             ]
    end

    test "merges two-word trailing header like Mounted on" do
      input = """
      Filesystem  Size  Used Avail Use% Mounted on
      /dev/sda1   100G   40G   60G  40% /
      tmpfs        16G    1G   15G   6% /tmp
      """

      rows = Parsers.cols(input)
      assert length(rows) == 2
      assert hd(rows)["Mounted on"] == "/"
      assert hd(rows)["Use%"] == "40%"
    end

    test "supports wide: true, custom headers, and headers: false" do
      docker = """
      CONTAINER ID   IMAGE          STATUS         NAMES
      abc123         postgres:16    Up 2 hours     db_main
      """

      assert Parsers.cols(docker, wide: true) == [
               %{
                 "CONTAINER ID" => "abc123",
                 "IMAGE" => "postgres:16",
                 "STATUS" => "Up 2 hours",
                 "NAMES" => "db_main"
               }
             ]

      raw = "alice 100\nbob 200\n"
      assert Parsers.cols(raw, headers: ["user", "score"]) == [
               %{"user" => "alice", "score" => "100"},
               %{"user" => "bob", "score" => "200"}
             ]

      assert Parsers.cols(raw, headers: false) == [["alice", "100"], ["bob", "200"]]
      assert Parsers.cols("") == []
    end
  end
end
