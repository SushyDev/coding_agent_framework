defmodule CodingAgentFramework.MailboxKeyTest do
  # `Mailbox.key/1` reads back the key a row's `reply_to` was written with (F-364).
  use ExUnit.Case, async: true

  doctest CodingAgentFramework.Mailbox, only: [key: 1]

  alias CodingAgentFramework.Mailbox

  test "a reply_to that is no key, or not of this module's forms, reads nil" do
    assert Mailbox.key("0b0f1c2e-uuid") == nil
    assert Mailbox.key("msg:9:operator") == nil
    assert Mailbox.key("msg:x:a1:b") == nil
    # A name may hold digits and colons; its length leads it, so the key is what follows.
    assert Mailbox.key("msg:3:a:12:b2k:1") == "k:1"
  end
end
