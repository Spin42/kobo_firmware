defmodule KoboFirmware.DeviceIdentityTest do
  use ExUnit.Case, async: true

  alias KoboFirmware.DeviceIdentity

  describe "parse_product/1" do
    test "returns the product from clean output" do
      assert DeviceIdentity.parse_product("spaColour") == {:ok, "spaColour"}
    end

    test "takes the last non-empty line when dd noise is merged in via the PTY" do
      output = """
      1+0 records in
      1+0 records out
      512 bytes (512B) copied, 0.000839 seconds, 595.9KB/s
      1+0 records in
      1+0 records out
      512 bytes (512B) copied, 0.002712 seconds, 184.4KB/s
      spaColour
      """

      assert DeviceIdentity.parse_product(output) == {:ok, "spaColour"}
    end

    test "trims carriage returns and surrounding whitespace" do
      assert DeviceIdentity.parse_product("monza\r\n") == {:ok, "monza"}
      assert DeviceIdentity.parse_product("  spaColour  \n\n") == {:ok, "spaColour"}
    end

    test "returns the missing-script marker as-is" do
      assert DeviceIdentity.parse_product("__no_kobo_config__\n") == {:ok, "__no_kobo_config__"}
    end

    test "errors on empty output" do
      assert DeviceIdentity.parse_product("") == :error
      assert DeviceIdentity.parse_product("\n\n  \n") == :error
    end
  end
end
