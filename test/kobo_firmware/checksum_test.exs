defmodule KoboFirmware.ChecksumTest do
  use ExUnit.Case, async: true

  alias KoboFirmware.Checksum

  describe "local!/1" do
    test "matches a known sha256 of an empty file" do
      path = tmp_file("")
      # sha256 of empty input
      assert Checksum.local!(path) ==
               "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    end

    test "matches a known sha256 of a short string" do
      path = tmp_file("abc")
      # sha256("abc")
      assert Checksum.local!(path) ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end

    test "produces the same hash regardless of chunk boundary" do
      # File large enough to span multiple 64KiB chunks.
      payload = :crypto.strong_rand_bytes(200_000)
      path = tmp_file(payload)

      expected =
        :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

      assert Checksum.local!(path) == expected
    end
  end

  describe "parse_sha256_output!/2" do
    test "parses standard sha256sum output" do
      out = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  /tmp/foo\n"

      assert Checksum.parse_sha256_output!(out, "/tmp/foo") ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end

    test "parses busybox binary-mode output (path prefixed with *)" do
      out = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad *foo\n"

      assert Checksum.parse_sha256_output!(out, "foo") ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end

    test "lower-cases uppercase hex" do
      out = "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD  x\n"

      assert Checksum.parse_sha256_output!(out, "x") ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end

    test "tolerates leading PTY noise" do
      out =
        "\r\n[some shell garbage]\nba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  /tmp/foo\n"

      assert Checksum.parse_sha256_output!(out, "/tmp/foo") ==
               "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    end

    test "raises on missing hash" do
      assert_raise RuntimeError, ~r/could not parse/, fn ->
        Checksum.parse_sha256_output!("sha256sum: not found\n", "/x")
      end
    end

    test "rejects a hash that is too short" do
      # 63 hex chars — should not match the 64-char anchored pattern.
      out = String.duplicate("a", 63) <> "  /x\n"

      assert_raise RuntimeError, ~r/could not parse/, fn ->
        Checksum.parse_sha256_output!(out, "/x")
      end
    end
  end

  defp tmp_file(contents) do
    path = Path.join(System.tmp_dir!(), "kobo-checksum-#{System.unique_integer([:positive])}")
    File.write!(path, contents)
    on_exit(fn -> File.rm(path) end)
    path
  end
end
