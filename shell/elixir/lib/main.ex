defmodule CLI do
  @moduledoc "The escript's entry point."

  def main(_args) do
    # Bytes in, bytes out: the line editor decodes UTF-8 itself, and everything written
    # is already UTF-8.
    :io.setopts(:standard_io, binary: true, encoding: :latin1)
    :io.setopts(:standard_error, encoding: :latin1)
    status = Shell.run()
    System.halt(status)
  end
end
