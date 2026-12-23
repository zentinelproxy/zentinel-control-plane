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

  for {label, prefix, response_prefix} <- [
        {"saml", "saml:", "samlp:"},
        {"saml2", "saml2:", "saml2p:"},
        {"default", "", "samlp:"},
        {"default in both", "", ""}
      ] do
    test "accepts the #{label} namespace style", context do
      xml = assertion(unquote(prefix)) |> sign(context) |> response(unquote(response_prefix))
      assert {:ok, %{name_id: "alice@example.com", attributes: attrs}} = validate(xml, context)
      assert attrs["groups"] == ["readers", "admins"]
    end

    test "rejects wrong audience and expired conditions, #{label}", context do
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

  test "accepts one prefix for both Response and Assertion", context do
    xml = assertion("ns1:") |> sign(context) |> response("ns1:")
    assert {:ok, %{name_id: "alice@example.com"}} = validate(xml, context)
  end

  test "several audiences: this one must be among them", context do
    join = "</saml:Audience><saml:Audience>"
    others = "https://one.example.com" <> join <> "https://two.example.com"
    xml = assertion("saml:", audience: others) |> sign(context) |> response()
    assert {:error, _} = validate(xml, context)

    xml = assertion("saml:", audience: others <> join <> @audience) |> sign(context) |> response()
    assert {:ok, _} = validate(xml, context)
  end
end
