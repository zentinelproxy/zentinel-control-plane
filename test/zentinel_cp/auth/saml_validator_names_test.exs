defmodule ZentinelCp.Auth.SamlValidatorNamesTest do
  use ExUnit.Case, async: true

  alias ZentinelCp.Auth.SamlValidator

  @audience "https://cp.example.com"
  @recipient "https://cp.example.com/auth/saml/acs"
  @issuer "https://idp.example.com"
  @request_id "_request-1"
  @assertion_ns "urn:oasis:names:tc:SAML:2.0:assertion"
  @protocol_ns "urn:oasis:names:tc:SAML:2.0:protocol"

  setup_all do
    %{cert: cert, key: key} = :public_key.pkix_test_root_cert(~c"idp", key: {:rsa, 2048, 65_537})
    {:ok, cert: cert, key: key}
  end

  defp timestamp(offset) do
    DateTime.utc_now()
    |> DateTime.add(offset, :second)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  # `prefix` is "saml:", "saml2:" or "" for the default namespace.
  defp assertion(prefix, overrides \\ []) do
    p = prefix
    xmlns = if p == "", do: "xmlns", else: "xmlns:" <> String.trim_trailing(p, ":")
    audience = overrides[:audience] || @audience
    conditions_until = overrides[:conditions_until] || timestamp(300)

    groups =
      Enum.map_join(overrides[:groups] || ["readers", "admins"], fn group ->
        "<#{p}AttributeValue>#{group}</#{p}AttributeValue>"
      end)

    ~s|<#{p}Assertion #{xmlns}="#{@assertion_ns}" ID="_a1" Version="2.0" IssueInstant="#{timestamp(0)}">| <>
      "<#{p}Issuer>#{@issuer}</#{p}Issuer><#{p}Subject><#{p}NameID>alice@example.com</#{p}NameID>" <>
      "<#{p}SubjectConfirmation Method=\"urn:oasis:names:tc:SAML:2.0:cm:bearer\">" <>
      ~s|<#{p}SubjectConfirmationData InResponseTo="#{@request_id}" NotOnOrAfter="#{timestamp(300)}" Recipient="#{@recipient}"/>| <>
      "</#{p}SubjectConfirmation></#{p}Subject>" <>
      "<#{p}Conditions NotOnOrAfter=\"#{conditions_until}\"><#{p}AudienceRestriction>" <>
      "<#{p}Audience>#{audience}</#{p}Audience></#{p}AudienceRestriction></#{p}Conditions>" <>
      "<#{p}AttributeStatement><#{p}Attribute Name=\"groups\">#{groups}</#{p}Attribute></#{p}AttributeStatement>" <>
      "</#{p}Assertion>"
  end

  defp sign(xml, %{key: key, cert: cert}) do
    {element, _} =
      xml |> String.to_charlist() |> :xmerl_scan.string(namespace_conformant: true, quiet: true)

    [:xmerl_dsig.sign(element, key, cert)]
    |> :xmerl.export(:xmerl_xml, prolog: [])
    |> :unicode.characters_to_binary()
  end

  defp response(assertion, prefix \\ "samlp:") do
    p = prefix
    xmlns = if p == "", do: "xmlns", else: "xmlns:" <> String.trim_trailing(p, ":")

    ~s|<#{p}Response #{xmlns}="#{@protocol_ns}" ID="_r1" Version="2.0" IssueInstant="#{timestamp(0)}">| <>
      "<#{p}Status><#{p}StatusCode Value=\"urn:oasis:names:tc:SAML:2.0:status:Success\"/></#{p}Status>" <>
      assertion <> "</#{p}Response>"
  end

  defp validate(xml, %{cert: cert}) do
    provider = %{
      entity_id: @issuer,
      certificate: :public_key.pem_encode([{:Certificate, cert, :not_encrypted}])
    }

    SamlValidator.validate(xml, provider,
      audience: @audience,
      recipient: @recipient,
      request_id: @request_id
    )
  end

  # Edits the signed text, and fails if there was nothing to edit.
  defp edit(xml, from, to) do
    assert String.contains?(xml, from)
    String.replace(xml, from, to, global: false)
  end

  for {label, prefix, response_prefix} <- [
        {"saml", "saml:", "samlp:"},
        {"saml2", "saml2:", "saml2p:"},
        {"default", "", "samlp:"},
        {"default in both", "", ""}
      ] do
    test "control: accepts the #{label} namespace style", context do
      xml = assertion(unquote(prefix)) |> sign(context) |> response(unquote(response_prefix))
      assert {:ok, %{name_id: "alice@example.com", attributes: attrs}} = validate(xml, context)
      assert attrs["groups"] == ["readers", "admins"]
    end

    test "control: rejects wrong audience and expired conditions, #{label}", context do
      for override <- [
            [audience: "https://other.example.com"],
            [conditions_until: timestamp(-600)]
          ] do
        xml =
          assertion(unquote(prefix), override)
          |> sign(context)
          |> response(unquote(response_prefix))

        assert {:error, reason} = validate(xml, context)
        assert reason in [:bad_audience, :stale_assertion]
      end
    end
  end

  for prefix <- ["saml", "saml2"], uri <- [@protocol_ns, "http://www.w3.org/2001/XMLSchema"] do
    test "audience: #{prefix} rebound to #{uri} on Conditions", context do
      xml =
        assertion(unquote(prefix) <> ":", audience: "https://other.example.com")
        |> sign(context)
        |> edit(
          "<#{unquote(prefix)}:Conditions ",
          "<#{unquote(prefix)}:Conditions xmlns:#{unquote(prefix)}=\"#{unquote(uri)}\" "
        )
        |> response()

      assert {:error, _} = validate(xml, context)
    end

    test "expiry: #{prefix} rebound to #{uri} on Conditions", context do
      xml =
        assertion(unquote(prefix) <> ":", conditions_until: timestamp(-600))
        |> sign(context)
        |> edit(
          "<#{unquote(prefix)}:Conditions ",
          "<#{unquote(prefix)}:Conditions xmlns:#{unquote(prefix)}=\"#{unquote(uri)}\" "
        )
        |> response()

      assert {:error, _} = validate(xml, context)
    end
  end

  test "audience: prefix rebound on Audience only", context do
    xml =
      assertion("saml:", audience: "https://other.example.com")
      |> sign(context)
      |> edit("<saml:Audience>", "<saml:Audience xmlns:saml=\"#{@protocol_ns}\">")
      |> response()

    assert {:error, _} = validate(xml, context)
  end

  test "attributes: prefix rebound on one AttributeValue", context do
    xml =
      assertion("saml:")
      |> sign(context)
      |> edit("<saml:AttributeValue>", "<saml:AttributeValue xmlns:saml=\"#{@protocol_ns}\">")
      |> response()

    assert {:error, _} = validate(xml, context)
  end

  for {label, uri} <- [{"another URI", @protocol_ns}, {"nothing", ""}] do
    test "default namespace set to #{label} on Conditions", context do
      xml =
        assertion("", audience: "https://other.example.com")
        |> sign(context)
        |> edit("<Conditions ", "<Conditions xmlns=\"#{unquote(uri)}\" ")
        |> response()

      assert {:error, _} = validate(xml, context)
    end
  end

  for {label, tag} <- [
        {"AttributeValue", "AttributeValue>"},
        {"Attribute", "Attribute Name"},
        {"AttributeStatement", "AttributeStatement>"}
      ] do
    test "attributes: saml2 rebound on #{label}", context do
      tag = "<saml2:" <> unquote(tag)

      rebound =
        String.replace(tag, unquote(label), "#{unquote(label)} xmlns:saml2=\"#{@protocol_ns}\"")

      xml = assertion("saml2:") |> sign(context) |> edit(tag, rebound) |> response()

      assert {:error, _} = validate(xml, context)
    end
  end

  test "control: accepts one prefix for both Response and Assertion", context do
    xml = assertion("ns1:") |> sign(context) |> response("ns1:")
    assert {:ok, %{name_id: "alice@example.com"}} = validate(xml, context)
  end

  test "control: accepts a repeated declaration of the same namespace", context do
    xml =
      assertion("saml2:")
      |> sign(context)
      |> edit("<saml2:Conditions ", "<saml2:Conditions xmlns:saml2=\"#{@assertion_ns}\" ")
      |> response()

    assert {:ok, %{name_id: "alice@example.com"}} = validate(xml, context)
  end

  test "rejects a prefix declared twice on the Assertion", context do
    for {first, second} <- [{@assertion_ns, @protocol_ns}, {@protocol_ns, @assertion_ns}] do
      xml =
        assertion("saml2:", audience: "https://other.example.com")
        |> sign(context)
        |> edit(
          "xmlns:saml2=\"#{@assertion_ns}\"",
          "xmlns:saml2=\"#{first}\" xmlns:saml2=\"#{second}\""
        )
        |> response()

      assert {:error, _} = validate(xml, context)
    end
  end

  test "several audiences: this one must be among them", context do
    join = "</saml:Audience><saml:Audience>"
    others = "https://one.example.com" <> join <> "https://two.example.com"
    xml = assertion("saml:", audience: others) |> sign(context) |> response()
    assert {:error, _} = validate(xml, context)

    xml = assertion("saml:", audience: others <> join <> @audience) |> sign(context) |> response()
    assert {:ok, _} = validate(xml, context)
  end

  # Character references do not change the canonical text.
  for {label, prefix} <- [{"saml", "saml:"}, {"default", ""}],
      {char, ref} <- [{".", "&#46;"}, {"&amp;", "&#38;"}, {"'", "&apos;"}, {"'", "&#39;"}] do
    test "text: #{label} audience with #{char} written as #{ref}", context do
      xml =
        assertion(unquote(prefix), audience: "https://other#{unquote(char)}example")
        |> sign(context)
        |> edit("other#{unquote(char)}example", "other#{unquote(ref)}example")
        |> response()

      assert {:error, _} = validate(xml, context)
    end

    test "text: #{label} group with #{char} written as #{ref} is not split", context do
      group = "x#{unquote(char)}admins"

      xml =
        assertion(unquote(prefix), groups: [group])
        |> sign(context)
        |> edit(group, "x#{unquote(ref)}admins")
        |> response()

      case validate(xml, context) do
        {:ok, %{attributes: attrs}} ->
          assert attrs["groups"] == [String.replace(group, "&amp;", "&")]

        {:error, _} ->
          :ok
      end
    end
  end

  test "an outsider cannot use an edited name or a self-made signature", context do
    signed = assertion("saml:") |> sign(context)

    renamed = signed |> edit("alice@example.com", "root@example.com") |> response()
    assert {:error, _} = validate(renamed, context)

    %{cert: cert, key: key} =
      :public_key.pkix_test_root_cert(~c"other", key: {:rsa, 2048, 65_537})

    forged =
      assertion("saml:")
      |> sign(%{cert: cert, key: key})
      |> edit("<saml:Conditions ", "<saml:Conditions xmlns:saml=\"#{@protocol_ns}\" ")
      |> response()

    assert {:error, _} = validate(forged, context)
  end
end
