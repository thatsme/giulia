defmodule Giulia.Projects.SourceRulesTest do
  @moduledoc """
  What reaches Git is safe: a name is one folder directly under the projects
  root, an address is a plain GitHub repository, a branch is a branch name.
  """
  use ExUnit.Case, async: true

  alias Giulia.Projects.{SourceFile, SourceRules}

  @url "https://github.com/acme/app"

  test "an address is stored in one form, with or without .git" do
    expected =
      {:ok, %{name: "app", url: @url <> ".git", branch: nil, credential: nil, paused: false}}

    assert SourceRules.parse("app", %{"url" => @url}) == expected
    assert SourceRules.parse("app", %{"url" => @url <> ".git"}) == expected

    assert {:ok, %{url: "https://github.com/acme_corp/a.b-c_d.git"}} =
             SourceRules.parse("x", %{"url" => "https://github.com/acme_corp/a.b-c_d"})
  end

  # Protects: no name leads outside the projects root or reads as an option.
  test "a name that is not a plain folder name is refused" do
    long = String.duplicate("a", 100)
    assert {:ok, _} = SourceRules.parse(long, %{"url" => @url})

    for name <-
          ["", ".", "..", "a/b", "a\\b", "-x", ".hidden", "a b", "a\n", "é", long <> "a"] ++
            [nil, 1] do
      assert {:error, {:invalid, _}} = SourceRules.parse(name, %{"url" => @url}), inspect(name)
    end
  end

  # Protects: credentials, other hosts and other protocols never reach Git.
  test "an address that is not a plain GitHub repository is refused" do
    for url <- [
          nil,
          "",
          42,
          "http://github.com/acme/app",
          "https://user:secret@github.com/acme/app",
          "https://github.com:443/acme/app",
          "https://github.com.example.org/acme/app",
          "https://example.org/acme/app",
          "https://github.com/acme",
          "https://github.com/acme/..",
          "https://github.com/../app",
          "https://github.com/acme/app/tree/main",
          "https://github.com/acme/app?x=1",
          "https://github.com/acme/app#x",
          "https://github.com/acme/app\n",
          "git@github.com:acme/app.git",
          "file:///etc",
          "--upload-pack=x"
        ] do
      assert {:error, {:invalid, _}} = SourceRules.parse("app", %{"url" => url}), inspect(url)
    end
  end

  test "a branch must be a name Git accepts and not an option" do
    for branch <- ["main", "feature/one", "v1.0"] do
      assert {:ok, %{branch: ^branch}} =
               SourceRules.parse("app", %{"url" => @url, "branch" => branch})
    end

    for branch <-
          ["", "-x", "a..b", "a b", "@{-1}", "x.lock", "a\0b", "a\n", 7] ++
            [String.duplicate("a", 201)] do
      assert {:error, {:invalid, _}} =
               SourceRules.parse("app", %{"url" => @url, "branch" => branch}),
             inspect(branch)
    end
  end

  # Protects: PUT replaces the whole entry, so a misspelt or unsupported field
  # must not silently mean its default.
  test "fields that are unknown or not supported are refused" do
    for extra <- [%{"brnach" => "x"}, %{"credential" => "Not A Name"}, %{"adopt" => true}] do
      assert {:error, {:invalid, _}} = SourceRules.parse("app", Map.put(extra, "url", @url))
    end

    assert {:ok, _} =
             SourceRules.parse("app", %{"url" => @url, "credential" => nil, "adopt" => false})

    assert {:error, {:invalid, _}} = SourceRules.parse("app", nil)
    assert {:error, {:invalid, _}} = SourceRules.parse("app", %{})
  end

  describe "the list on disk" do
    setup do
      dir = Path.join(System.tmp_dir!(), "giulia_sources_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      %{list: Path.join(dir, "project_sources.json")}
    end

    test "is empty without a file, and read back as written", %{list: file} do
      assert SourceFile.read(file) == {:ok, []}
      {:ok, a} = SourceRules.parse("a", %{"url" => @url})
      {:ok, b} = SourceRules.parse("b", %{"url" => @url, "branch" => "dev"})
      assert SourceFile.write(file, [a, b]) == :ok
      assert SourceFile.read(file) == {:ok, [a, b]}
      assert File.ls!(Path.dirname(file)) == ["project_sources.json"]
    end

    # Protects: an entry edited by hand passes the same rules as a request.
    test "is refused whole when any of it is invalid", %{list: file} do
      File.mkdir_p!(Path.dirname(file))
      entry = ~s({"name": "a", "url": "#{@url}"})

      for text <- [
            "",
            "{",
            "{}",
            "[1]",
            "[{}]",
            ~s([{"name": "../x", "url": "#{@url}"}]),
            "[#{entry}, #{String.replace(entry, ~s("a"), ~s("A"))}]"
          ] do
        File.write!(file, text)
        assert {:error, message} = SourceFile.read(file)
        assert message =~ file
      end
    end

    test "a folder that cannot be written is an error", %{list: file} do
      File.mkdir_p!(file)
      assert {:error, message} = SourceFile.write(file, [])
      assert message =~ "cannot write"
    end
  end
end
