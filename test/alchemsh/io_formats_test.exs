defmodule Alchemsh.IOFormatsTest do
  use ExUnit.Case, async: false

  alias Alchemsh.Context
  alias Alchemsh.Error
  alias Alchemsh.Helpers
  alias Alchemsh.IOFormats
  alias Alchemsh.Parsers
  alias Alchemsh.Result

  setup do
    tmp_dir =
      Path.join(
        System.tmp_dir!(),
        "alchemsh_io_formats_test_#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(tmp_dir)

    orig_ctx = Process.get(:alchemsh_ctx)
    orig_path = System.get_env("PATH")
    orig_wayland = System.get_env("WAYLAND_DISPLAY")
    orig_clip_store = System.get_env("MOCK_CLIP_STORE")

    on_exit(fn ->
      File.rm_rf!(tmp_dir)

      if orig_ctx do
        Process.put(:alchemsh_ctx, orig_ctx)
      else
        Process.delete(:alchemsh_ctx)
      end

      restore_env("PATH", orig_path)
      restore_env("WAYLAND_DISPLAY", orig_wayland)
      restore_env("MOCK_CLIP_STORE", orig_clip_store)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  defp restore_env(key, nil), do: System.delete_env(key)
  defp restore_env(key, val), do: System.put_env(key, val)

  # ---------------------------------------------------------------------------
  # TOML Parser Tests
  # ---------------------------------------------------------------------------

  describe "parse_toml/1" do
    test "parses comments, scalars, hex/octal/binary ints, floats, booleans, and ISO dates" do
      toml = """
      # Top-level comment
      title = "Alchemsh Config" # inline comment
      enabled = true
      disabled = false
      count = 1_000_000
      neg = -42
      pos = +99
      hex = 0xdead_beef
      oct = 0o755
      bin = 0b1101_0110
      pi = 3.14159
      neg_float = -0.01
      sci = 1e5
      sci_neg = 1.5E-3
      sci_under = 1_000.5_0e2
      odt = 2025-05-27T07:32:00Z
      odt_space = 2025-05-27 07:32:00+02:00
      ldt = 2025-05-27T07:32:00.123456
      ldate = 2025-05-27
      ltime = 07:32:00
      """

      parsed = IOFormats.parse_toml(toml)

      assert parsed["title"] == "Alchemsh Config"
      assert parsed["enabled"] == true
      assert parsed["disabled"] == false
      assert parsed["count"] == 1_000_000
      assert parsed["neg"] == -42
      assert parsed["pos"] == 99
      assert parsed["hex"] == 0xDEADBEEF
      assert parsed["oct"] == 0o755
      assert parsed["bin"] == 0b11010110
      assert_in_delta parsed["pi"], 3.14159, 1.0e-9
      assert_in_delta parsed["neg_float"], -0.01, 1.0e-9
      assert_in_delta parsed["sci"], 100_000.0, 1.0e-9
      assert_in_delta parsed["sci_neg"], 0.0015, 1.0e-9
      assert_in_delta parsed["sci_under"], 100_050.0, 1.0e-9
      assert parsed["odt"] == "2025-05-27T07:32:00Z"
      assert parsed["odt_space"] == "2025-05-27 07:32:00+02:00"
      assert parsed["ldt"] == "2025-05-27T07:32:00.123456"
      assert parsed["ldate"] == "2025-05-27"
      assert parsed["ltime"] == "07:32:00"
    end

    test "parses basic, literal, and multiline strings with escapes and line-ending backslashes" do
      toml = """
      basic = "line1\\nline2\\t\\"quoted\\"\\\\end\\r\\b\\f"
      unicode = "\\u0041\\u00E9\\U00000042"
      literal = 'C:\\Users\\alice\\new\\tfile'
      ml_basic = \"\"\"
      first line
      second "quoted" line\"\"\"
      ml_trimmed = \"\"\"
      alpha \\
        beta \\
        gamma\"\"\"
      ml_trailing_quotes = \"\"\"hello\"\"\"\"
      ml_two_trailing = \"\"\"hello\"\"\"\"\"
      ml_literal = '''
      raw \\n line
      second 'quoted' line'''
      ml_lit_trailing = '''hi''''
      """

      parsed = IOFormats.parse_toml(toml)

      assert parsed["basic"] == "line1\nline2\t\"quoted\"\\end\r\b\f"
      assert parsed["unicode"] == <<"A", 0xC3, 0xA9, "B">>
      assert parsed["literal"] == "C:\\Users\\alice\\new\\tfile"
      assert parsed["ml_basic"] == "first line\nsecond \"quoted\" line"
      assert parsed["ml_trimmed"] == "alpha beta gamma"
      assert parsed["ml_trailing_quotes"] == "hello\""
      assert parsed["ml_two_trailing"] == "hello\"\""
      assert parsed["ml_literal"] == "raw \\n line\nsecond 'quoted' line"
      assert parsed["ml_lit_trailing"] == "hi'"
    end

    test "parses nested tables, dotted keys, quoted keys, and re-opened parent tables" do
      toml = """
      a.b.c = 1
      "quoted.key" = "yes"
      'lit.key' = "no"

      [server.tls]
      enabled = true
      cert = "/etc/ssl/cert.pem"

      [server]
      host = "127.0.0.1"
      port = 8080

      [target.'cfg(unix)'.dependencies]
      libc = "0.2"
      """

      assert IOFormats.parse_toml(toml) == %{
               "a" => %{"b" => %{"c" => 1}},
               "quoted.key" => "yes",
               "lit.key" => "no",
               "server" => %{
                 "host" => "127.0.0.1",
                 "port" => 8080,
                 "tls" => %{
                   "enabled" => true,
                   "cert" => "/etc/ssl/cert.pem"
                 }
               },
               "target" => %{
                 "cfg(unix)" => %{
                   "dependencies" => %{
                     "libc" => "0.2"
                   }
                 }
               }
             }
    end

    test "parses arrays of tables, nested arrays of tables, and subtables under arrays" do
      toml = """
      [[fruits]]
      name = "apple"

      [fruits.physical]
      color = "red"
      shape = "round"

      [[fruits.varieties]]
      name = "red delicious"

      [[fruits.varieties]]
      name = "granny smith"

      [[fruits]]
      name = "banana"

      [[fruits.varieties]]
      name = "plantain"

      [[nested.items]]
      id = 1

      [[nested.items]]
      id = 2
      """

      assert IOFormats.parse_toml(toml) == %{
               "fruits" => [
                 %{
                   "name" => "apple",
                   "physical" => %{"color" => "red", "shape" => "round"},
                   "varieties" => [
                     %{"name" => "red delicious"},
                     %{"name" => "granny smith"}
                   ]
                 },
                 %{
                   "name" => "banana",
                   "varieties" => [
                     %{"name" => "plantain"}
                   ]
                 }
               ],
               "nested" => %{
                 "items" => [
                   %{"id" => 1},
                   %{"id" => 2}
                 ]
               }
             }
    end

    test "parses multiline arrays with comments, trailing commas, and inline tables" do
      toml = """
      empty_arr = []
      empty_tbl = {}
      inline = { a = 1, b = "x", nested = { c = true }, d.e = [1, 2] }
      ports = [
        # HTTP
        80,
        # HTTPS
        443,
        8080,
      ]
      matrix = [
        [1, 2],
        [3, 4],
      ]
      authors = [
        { name = "Alice", role = "dev" },
        { name = "Bob", role = "ops" },
      ]
      """

      assert IOFormats.parse_toml(toml) == %{
               "empty_arr" => [],
               "empty_tbl" => %{},
               "inline" => %{
                 "a" => 1,
                 "b" => "x",
                 "nested" => %{"c" => true},
                 "d" => %{"e" => [1, 2]}
               },
               "ports" => [80, 443, 8080],
               "matrix" => [[1, 2], [3, 4]],
               "authors" => [
                 %{"name" => "Alice", "role" => "dev"},
                 %{"name" => "Bob", "role" => "ops"}
               ]
             }
    end

    test "parses real-world Cargo.toml, colors.toml, starship.toml, and pyproject.toml samples" do
      cargo = """
      [package]
      name = "demo-cli"
      version = "0.2.1"
      edition = "2021"

      [dependencies]
      serde = { version = "1.0", features = ["derive"] }
      clap.version = "4.5"
      clap.features = ["derive", "env"]

      [[bin]]
      name = "demo"
      path = "src/main.rs"

      [profile.release]
      lto = true
      opt-level = 3
      """

      parsed_cargo = IOFormats.parse_toml(cargo)
      assert parsed_cargo["package"]["name"] == "demo-cli"
      assert parsed_cargo["dependencies"]["serde"] == %{"version" => "1.0", "features" => ["derive"]}
      assert parsed_cargo["dependencies"]["clap"] == %{"version" => "4.5", "features" => ["derive", "env"]}
      assert parsed_cargo["bin"] == [%{"name" => "demo", "path" => "src/main.rs"}]
      assert parsed_cargo["profile"]["release"] == %{"lto" => true, "opt-level" => 3}

      colors = """
      # Theme colors
      background = "#1e1e2e" # base
      foreground = "#cdd6f4"
      accent = '#89b4fa' # blue
      """

      assert IOFormats.parse_toml(colors) == %{
               "background" => "#1e1e2e",
               "foreground" => "#cdd6f4",
               "accent" => "#89b4fa"
             }

      starship = """
      add_newline = false
      command_timeout = 1000
      format = \"\"\"
      $username\\
      $directory\\
      $character\"\"\"

      [character]
      success_symbol = "[>](bold green)"
      error_symbol = "[x](bold red)"
      """

      parsed_starship = IOFormats.parse_toml(starship)
      assert parsed_starship["add_newline"] == false
      assert parsed_starship["format"] == "$username$directory$character"
      assert parsed_starship["character"]["success_symbol"] == "[>](bold green)"

      pyproject = """
      [build-system]
      requires = ["setuptools>=61.0", "wheel"]
      build-backend = "setuptools.build_meta"

      [project]
      name = "demo-pkg"
      version = "1.2.3"
      authors = [
        { name = "Alice", email = "alice@example.com" },
      ]

      [tool.ruff.lint]
      select = [
        "E",
        "F",
      ]
      """

      parsed_pyproject = IOFormats.parse_toml(pyproject)
      assert parsed_pyproject["build-system"]["requires"] == ["setuptools>=61.0", "wheel"]
      assert parsed_pyproject["project"]["authors"] == [%{"name" => "Alice", "email" => "alice@example.com"}]
      assert parsed_pyproject["tool"]["ruff"]["lint"]["select"] == ["E", "F"]
    end

    test "accepts Alchemsh.Result and strips UTF-8 BOM" do
      bom_toml = <<0xEF, 0xBB, 0xBF>> <> "key = \"val\"\n"
      assert IOFormats.parse_toml(bom_toml) == %{"key" => "val"}
      assert IOFormats.parse_toml(%Result{out: "x = 42\n"}) == %{"x" => 42}
      assert IOFormats.parse_toml(%Result{out: nil}) == %{}
    end

    test "raises Alchemsh.Error on invalid TOML syntax" do
      assert_raise Error, fn -> IOFormats.parse_toml("broken = \"unterminated") end
      assert_raise Error, fn -> IOFormats.parse_toml("[unclosed") end
      assert_raise Error, fn -> IOFormats.parse_toml("a = 1 extra") end
      assert_raise Error, fn -> IOFormats.parse_toml("a = unquoted_word") end
      assert_raise Error, fn -> IOFormats.parse_toml("missing_equals") end
    end
  end

  # ---------------------------------------------------------------------------
  # TOML Encoder Tests
  # ---------------------------------------------------------------------------

  describe "encode_toml/1" do
    test "serializes scalars first, then sections, then array of tables, and round-trips" do
      data = %{
        "title" => "Service",
        "port" => 8080,
        "enabled" => true,
        "tags" => ["web", "api"],
        "empty_section" => %{},
        "special.key" => "quoted",
        "database" => %{
          "host" => "localhost",
          "pool" => %{"min" => 2, "max" => 10}
        },
        "servers" => [
          %{"name" => "alpha", "ip" => "10.0.0.1", "meta" => %{"region" => "us"}},
          %{"name" => "beta", "ip" => "10.0.0.2"}
        ]
      }

      encoded = IOFormats.encode_toml(data)

      # Scalars appear before [database] which appears before [[servers]]
      title_pos = :binary.match(encoded, "title = \"Service\"") |> elem(0)
      db_pos = :binary.match(encoded, "[database]") |> elem(0)
      servers_pos = :binary.match(encoded, "[[servers]]") |> elem(0)

      assert title_pos < db_pos
      assert db_pos < servers_pos
      assert String.contains?(encoded, "\"special.key\" = \"quoted\"")
      assert String.contains?(encoded, "[database.pool]")
      assert String.contains?(encoded, "[servers.meta]")

      assert IOFormats.parse_toml(encoded) == data
    end

    test "handles empty map, atom keys, mixed arrays with inline tables, and escapes" do
      assert IOFormats.encode_toml(%{}) == ""

      data = %{
        note: "line1\nline2\t\"q\"\\",
        mixed: [1, %{a: "x", b: 2}],
        created: ~D[2025-03-01]
      }

      encoded = IOFormats.encode_toml(data)
      parsed = IOFormats.parse_toml(encoded)

      assert parsed == %{
               "note" => "line1\nline2\t\"q\"\\",
               "mixed" => [1, %{"a" => "x", "b" => 2}],
               "created" => "2025-03-01"
             }
    end
  end

  # ---------------------------------------------------------------------------
  # RFC-4180 CSV Encoder Tests
  # ---------------------------------------------------------------------------

  describe "to_csv/2" do
    test "encodes list of maps with sorted headers and custom headers option" do
      rows = [
        %{"name" => "alice", "age" => 30, "role" => "admin"},
        %{"name" => "bob", "age" => 25, "role" => "user"}
      ]

      assert IOFormats.to_csv(rows) == "age,name,role\n30,alice,admin\n25,bob,user\n"

      assert IOFormats.to_csv(rows, headers: ["name", "role"]) ==
               "name,role\nalice,admin\nbob,user\n"

      assert IOFormats.to_csv(rows, headers: false) == "30,alice,admin\n25,bob,user\n"
    end

    test "quotes delimiters, quotes, CR, and LF and round-trips with Parsers.csv/2" do
      rows = [
        %{
          "name" => "Smith, Jane",
          "bio" => "line 1\nline 2",
          "quote" => "She said \"hello\"",
          "cr" => "a\rb"
        },
        %{
          "name" => "Plain",
          "bio" => "",
          "quote" => "\"quoted\"",
          "cr" => "ok"
        }
      ]

      csv_text = IOFormats.to_csv(rows, headers: ["name", "bio", "quote", "cr"])

      assert csv_text ==
               "name,bio,quote,cr\n" <>
                 "\"Smith, Jane\",\"line 1\nline 2\",\"She said \"\"hello\"\"\",\"a\rb\"\n" <>
                 "Plain,,\"\"\"quoted\"\"\",ok\n"

      assert Parsers.csv(csv_text) == rows
    end

    test "encodes list of lists and custom TSV delimiter round-trip" do
      lists = [["host", "port", "note"], ["web1", 80, "a\tb"], ["web2", 443, nil]]
      tsv = IOFormats.to_csv(lists, delimiter: "\t")
      assert tsv == "host\tport\tnote\nweb1\t80\t\"a\tb\"\nweb2\t443\t\n"

      assert Parsers.csv(tsv, delimiter: "\t") == [
               %{"host" => "web1", "port" => "80", "note" => "a\tb"},
               %{"host" => "web2", "port" => "443", "note" => ""}
             ]

      assert IOFormats.to_csv([]) == ""
      assert IOFormats.to_csv([], headers: ["a", "b"]) == "a,b\n"
    end
  end

  # ---------------------------------------------------------------------------
  # Auto-format open/1,2 and save/2,3 Tests
  # ---------------------------------------------------------------------------

  describe "open/1,2 and save/2,3" do
    test "resolves paths relative to Alchemsh.current().cwd and round-trips all formats", %{
      tmp_dir: tmp_dir
    } do
      Alchemsh.commit(Context.new(cwd: tmp_dir))

      # JSON
      json_data = %{"app" => "alchemsh", "count" => 3, "items" => [1, 2]}
      assert :ok == IOFormats.save(json_data, "data.json")
      assert String.ends_with?(File.read!(Path.join(tmp_dir, "data.json")), "\n")
      assert IOFormats.open("data.json") == json_data

      # JSONL & NDJSON
      jsonl_data = [%{"id" => 1}, %{"id" => 2}]
      assert :ok == IOFormats.save(jsonl_data, "events.jsonl")
      assert IOFormats.open("events.jsonl") == jsonl_data
      assert :ok == IOFormats.save(jsonl_data, "events.ndjson")
      assert IOFormats.open("events.ndjson") == jsonl_data

      # CSV
      csv_rows = [%{"k" => "a,b", "v" => "1"}, %{"k" => "c", "v" => "2"}]
      assert :ok == IOFormats.save(csv_rows, "table.csv")
      assert IOFormats.open("table.csv") == csv_rows

      # TSV
      tsv_rows = [%{"host" => "web1", "note" => "a\tb"}]
      assert :ok == IOFormats.save(tsv_rows, "table.tsv")
      assert IOFormats.open("table.tsv") == tsv_rows

      # TOML
      toml_data = %{"name" => "demo", "db" => %{"port" => 5432}}
      assert :ok == IOFormats.save(toml_data, "config.toml")
      assert IOFormats.open("config.toml") == toml_data

      # .env, .properties, .ini, and os-release
      env_data = %{"APP_ENV" => "prod", "GREETING" => "hello world"}
      assert :ok == IOFormats.save(env_data, ".env")
      assert IOFormats.open(".env") == env_data

      assert :ok == IOFormats.save(env_data, "app.properties")
      assert IOFormats.open("app.properties") == env_data

      assert :ok == IOFormats.save(env_data, "settings.ini")
      assert IOFormats.open("settings.ini") == env_data

      File.write!(Path.join(tmp_dir, "os-release"), "NAME=\"Arch Linux\"\nID=arch\n")
      assert IOFormats.open("os-release") == %{"NAME" => "Arch Linux", "ID" => "arch"}

      # Raw binary and non-binary fallback
      assert :ok == IOFormats.save("plain text body", "notes.txt")
      assert IOFormats.open("notes.txt") == "plain text body"

      assert :ok == IOFormats.save({:ok, 123}, "term.txt")
      assert IOFormats.open("term.txt") == "{:ok, 123}\n"
    end

    test "supports explicit :format override and mkdir: true", %{tmp_dir: tmp_dir} do
      Alchemsh.commit(Context.new(cwd: tmp_dir))

      data = %{"nested" => %{"value" => 99}}
      assert :ok == IOFormats.save(data, "deep/sub/dir/custom.dat", format: :toml, mkdir: true)
      assert IOFormats.open("deep/sub/dir/custom.dat", format: :toml) == data

      raw = IOFormats.open("deep/sub/dir/custom.dat", format: :raw)
      assert String.contains?(raw, "[nested]")
      assert String.contains?(raw, "value = 99")
    end
  end

  # ---------------------------------------------------------------------------
  # System Clipboard Tests (using mock executable scripts on PATH)
  # ---------------------------------------------------------------------------

  describe "detect_clipboard/1, clip/1,2, and paste/0,1" do
    test "detects backends in precedence order and respects opts[:backends]", %{tmp_dir: tmp_dir} do
      bin_all = Path.join(tmp_dir, "bin_all")
      bin_x11 = Path.join(tmp_dir, "bin_x11")
      bin_xsel = Path.join(tmp_dir, "bin_xsel")
      bin_wl = Path.join(tmp_dir, "bin_wl")
      bin_empty = Path.join(tmp_dir, "bin_empty")

      Enum.each([bin_all, bin_x11, bin_xsel, bin_wl, bin_empty], &File.mkdir_p!/1)

      for name <- ["wl-copy", "wl-paste", "pbcopy", "pbpaste", "xclip", "xsel"] do
        write_mock_script!(bin_all, name, "#!/bin/sh\nexit 0\n")
      end

      write_mock_script!(bin_x11, "xclip", "#!/bin/sh\nexit 0\n")
      write_mock_script!(bin_xsel, "xsel", "#!/bin/sh\nexit 0\n")
      write_mock_script!(bin_wl, "wl-copy", "#!/bin/sh\nexit 0\n")
      write_mock_script!(bin_wl, "wl-paste", "#!/bin/sh\nexit 0\n")

      # Wayland preferred when WAYLAND_DISPLAY is set
      assert {:ok, %{backend: :wayland}} =
               IOFormats.detect_clipboard(path: [bin_all], wayland_display: "wayland-0")

      # macOS preferred over xclip/xsel when WAYLAND_DISPLAY is unset
      assert {:ok, %{backend: :macos}} =
               IOFormats.detect_clipboard(path: [bin_all], wayland_display: nil)

      # X11 xclip
      assert {:ok, %{backend: :xclip, copy: {_, ["-selection", "clipboard"]}, paste: {_, ["-selection", "clipboard", "-o"]}}} =
               IOFormats.detect_clipboard(path: [bin_x11], wayland_display: nil)

      # X11 xsel
      assert {:ok, %{backend: :xsel, copy: {_, ["--clipboard", "--input"]}, paste: {_, ["--clipboard", "--output"]}}} =
               IOFormats.detect_clipboard(path: [bin_xsel], wayland_display: nil)

      # Fallback wl-copy/wl-paste even without WAYLAND_DISPLAY when nothing else exists
      assert {:ok, %{backend: :wayland}} =
               IOFormats.detect_clipboard(path: [bin_wl], wayland_display: nil)

      # Empty PATH or empty backends -> :error
      assert :error == IOFormats.detect_clipboard(path: [bin_empty], wayland_display: nil)
      assert :error == IOFormats.detect_clipboard(path: [bin_all], backends: [])

      # Restricted backends option
      assert {:ok, %{backend: :xsel}} =
               IOFormats.detect_clipboard(path: [bin_all], backends: [:xsel])
    end

    test "clip/2 and paste/1 work end-to-end with mock Wayland scripts on PATH", %{
      tmp_dir: tmp_dir
    } do
      bin_dir = Path.join(tmp_dir, "wl_bin")
      clip_file = Path.join(tmp_dir, "clip_store.txt")
      File.mkdir_p!(bin_dir)

      write_mock_script!(bin_dir, "wl-copy", """
      #!/bin/sh
      cat > "$MOCK_CLIP_STORE"
      """)

      write_mock_script!(bin_dir, "wl-paste", """
      #!/bin/sh
      cat "$MOCK_CLIP_STORE"
      """)

      System.put_env("MOCK_CLIP_STORE", clip_file)
      System.put_env("WAYLAND_DISPLAY", "wayland-test")
      System.put_env("PATH", bin_dir <> ":" <> (System.get_env("PATH") || "/usr/bin:/bin"))

      # Binary text preserved verbatim and returned unchanged for pipelines
      assert "hello world\n" == IOFormats.clip("hello world\n")
      assert IOFormats.paste() == "hello world\n"
      assert IOFormats.paste(trim: true) == "hello world"

      # Special shell characters are never interpreted
      tricky = "$HOME 'single' \"double\" `id` ; echo pwned\nline2"
      assert tricky == IOFormats.clip(tricky)
      assert IOFormats.paste() == tricky

      # List of maps formatted via Helpers.table/1 and returned unchanged
      rows = [%{"name" => "alice", "score" => 10}, %{"name" => "bob", "score" => 20}]
      assert rows == IOFormats.clip(rows)
      assert IOFormats.paste() == Helpers.table(rows)

      # Map formatted via JSON.encode!/1 and returned unchanged
      map = %{"ok" => true, "n" => 7}
      assert map == IOFormats.clip(map)
      assert JSON.decode!(IOFormats.paste()) == map

      # Result struct and other Elixir terms
      res = %Result{status: 0, out: "from result"}
      assert res == IOFormats.clip(res)
      assert IOFormats.paste() == "from result"

      assert 42 == IOFormats.clip(42)
      assert IOFormats.paste() == "42"

      assert {:ok, :done} == IOFormats.clip({:ok, :done})
      assert IOFormats.paste() == "{:ok, :done}"
    end

    test "clip/2 and paste/1 work with mock xclip and xsel scripts", %{tmp_dir: tmp_dir} do
      clip_file = Path.join(tmp_dir, "x11_clip.txt")
      System.put_env("MOCK_CLIP_STORE", clip_file)
      System.delete_env("WAYLAND_DISPLAY")

      # xclip mock checking -o flag
      xclip_bin = Path.join(tmp_dir, "xclip_bin")
      File.mkdir_p!(xclip_bin)

      write_mock_script!(xclip_bin, "xclip", """
      #!/bin/sh
      for arg in "$@"; do
        if [ "$arg" = "-o" ]; then
          cat "$MOCK_CLIP_STORE"
          exit 0
        fi
      done
      cat > "$MOCK_CLIP_STORE"
      """)

      assert "via xclip" == IOFormats.clip("via xclip", path: [xclip_bin], backends: [:xclip])
      assert IOFormats.paste(path: [xclip_bin], backends: [:xclip]) == "via xclip"

      # xsel mock checking --output vs --input
      xsel_bin = Path.join(tmp_dir, "xsel_bin")
      File.mkdir_p!(xsel_bin)

      write_mock_script!(xsel_bin, "xsel", """
      #!/bin/sh
      for arg in "$@"; do
        if [ "$arg" = "--output" ]; then
          cat "$MOCK_CLIP_STORE"
          exit 0
        fi
      done
      cat > "$MOCK_CLIP_STORE"
      """)

      assert "via xsel" == IOFormats.clip("via xsel", path: [xsel_bin], backends: [:xsel])
      assert IOFormats.paste(path: [xsel_bin], backends: [:xsel]) == "via xsel"
    end

    test "raises Alchemsh.Error when no clipboard tool is available or command fails", %{
      tmp_dir: tmp_dir
    } do
      assert_raise Error, ~r/no clipboard utility found/, fn ->
        IOFormats.clip("data", backends: [])
      end

      assert_raise Error, ~r/no clipboard utility found/, fn ->
        IOFormats.paste(backends: [])
      end

      fail_bin = Path.join(tmp_dir, "fail_bin")
      File.mkdir_p!(fail_bin)

      write_mock_script!(fail_bin, "pbcopy", """
      #!/bin/sh
      echo "copy error" >&2
      exit 2
      """)

      write_mock_script!(fail_bin, "pbpaste", """
      #!/bin/sh
      exit 3
      """)

      assert_raise Error, ~r/clipboard copy failed \(exit 2\): copy error/, fn ->
        IOFormats.clip("data", path: [fail_bin], backends: [:macos])
      end

      assert_raise Error, ~r/clipboard paste failed \(exit 3\)/, fn ->
        IOFormats.paste(path: [fail_bin], backends: [:macos])
      end
    end
  end

  defp write_mock_script!(dir, name, content) do
    path = Path.join(dir, name)
    File.write!(path, content)
    File.chmod!(path, 0o755)
    path
  end
end
