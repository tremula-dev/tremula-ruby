# frozen_string_literal: true

require "test_helper"

class WireVectorsTest < Minitest::Test
  def hex(str)
    [str.delete(" ")].pack("H*")
  end

  def to_hex(bytes)
    bytes.unpack1("H*")
  end

  # --- All 14 Official Protocol Hex Test Vectors ---

  def test_vector_01_request_ping
    raw = hex("11 00 0001 00000006 816470696e67")
    frame = Tremula::Frame.decode(raw)
    assert frame.request?
    assert_equal 1, frame.id
    assert_equal 0x00, frame.flags
    assert_equal ["ping"], frame.decode_payload

    encoded = Tremula::Frame.encode_request(Tremula::Request.new("ping"), id: 1)
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_02_response_pong
    raw = hex("12 00 0001 00000005 64706f6e67")
    frame = Tremula::Frame.decode(raw)
    assert frame.response?
    assert_equal 1, frame.id
    assert_equal "pong", frame.decode_payload

    encoded = Tremula::Frame.encode(Tremula::Frame::TYPE_RESPONSE, 1, Tremula::CBOR.encode("pong"))
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_03_request_get
    raw = hex("11 00 0002 00000016 82636765747073657373696f6e732e73312e75736572")
    frame = Tremula::Frame.decode(raw)
    assert frame.request?
    assert_equal 2, frame.id
    assert_equal ["get", "sessions.s1.user"], frame.decode_payload

    encoded = Tremula::Frame.encode_request(Tremula::Request.new("get", "sessions.s1.user"), id: 2)
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_04_request_set_with_ttl
    raw = hex("11 00 0003 0000001f 84637365746d73657373696f6e732e73312e6e05a16674746c5f6d7319ea60")
    frame = Tremula::Frame.decode(raw)
    assert frame.request?
    assert_equal 3, frame.id
    assert_equal ["set", "sessions.s1.n", 5, { "ttl_ms" => 60_000 }], frame.decode_payload

    req = Tremula::Request.new("set", "sessions.s1.n", 5, { "ttl_ms" => 60_000 })
    encoded = Tremula::Frame.encode_request(req, id: 3)
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_05_response_true
    raw = hex("12 00 0003 00000001 f5")
    frame = Tremula::Frame.decode(raw)
    assert frame.response?
    assert_equal 3, frame.id
    assert_equal true, frame.decode_payload

    encoded = Tremula::Frame.encode(Tremula::Frame::TYPE_RESPONSE, 3, Tremula::CBOR.encode(true))
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_06_request_expire_null_value
    raw = hex("11 00 0004 00000016 84666578706972656161f6a16674746c5f6d731903e8")
    frame = Tremula::Frame.decode(raw)
    assert frame.request?
    assert_equal 4, frame.id
    assert_equal ["expire", "a", nil, { "ttl_ms" => 1000 }], frame.decode_payload

    req = Tremula::Request.new("expire", "a", nil, { "ttl_ms" => 1000 })
    encoded = Tremula::Frame.encode_request(req, id: 4)
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_07_request_no_reply
    raw = hex("11 01 0000 0000000b 8264696e63726468697473")
    frame = Tremula::Frame.decode(raw)
    assert frame.request?
    assert frame.no_reply?
    assert_equal 0, frame.id
    assert_equal ["incr", "hits"], frame.decode_payload

    req = Tremula::Request.new("incr", "hits")
    encoded = Tremula::Frame.encode_request(req, id: 0, flags: Tremula::Frame::FLAG_NO_REPLY)
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_08_error_wrongtype
    raw = hex("13 00 0005 00000023 a264636f64656957524f4e4754595045676d6573736167656a6e6f742061206c697374")
    frame = Tremula::Frame.decode(raw)
    assert frame.error?
    assert_equal 5, frame.id
    assert_equal({ "code" => "WRONGTYPE", "message" => "not a list" }, frame.decode_payload)

    err = frame.decode_error
    assert_instance_of Tremula::WrongTypeError, err
    assert_equal "WRONGTYPE", err.code
    assert_equal "not a list", err.detail

    encoded = Tremula::Frame.encode(
      Tremula::Frame::TYPE_ERROR,
      5,
      Tremula::CBOR.encode({ "code" => "WRONGTYPE", "message" => "not a list" })
    )
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_09_request_watch
    raw = hex("11 00 0006 00000009 826577617463686161")
    frame = Tremula::Frame.decode(raw)
    assert frame.request?
    assert_equal 6, frame.id
    assert_equal ["watch", "a"], frame.decode_payload

    encoded = Tremula::Frame.encode_request(Tremula::Request.new("watch", "a"), id: 6)
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_10_response_watch_ack
    raw = hex("12 00 0006 00000008 a164706174686161")
    frame = Tremula::Frame.decode(raw)
    assert frame.response?
    assert_equal 6, frame.id
    assert_equal({ "path" => "a" }, frame.decode_payload)

    encoded = Tremula::Frame.encode(Tremula::Frame::TYPE_RESPONSE, 6, Tremula::CBOR.encode({ "path" => "a" }))
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_11_push_watch_change
    raw = hex("14 00 0006 00000030 a5646b696e64657761746368656576656e74666368616e6765626f7063736574647061746863612e626576616c756501")
    frame = Tremula::Frame.decode(raw)
    assert frame.push?
    refute frame.end_of_stream?
    assert_equal 6, frame.id
    expected = { "kind" => "watch", "event" => "change", "op" => "set", "path" => "a.b", "value" => 1 }
    assert_equal expected, frame.decode_payload

    encoded = Tremula::Frame.encode(Tremula::Frame::TYPE_PUSH, 6, Tremula::CBOR.encode(expected))
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_12_push_end_of_stream
    raw = hex("14 08 0006 0000002e a4646b696e64657761746368656576656e7466636c6f7365646470617468616166726561736f6e666c6167676564")
    frame = Tremula::Frame.decode(raw)
    assert frame.push?
    assert frame.end_of_stream?
    assert_equal 6, frame.id
    expected = { "kind" => "watch", "event" => "closed", "path" => "a", "reason" => "lagged" }
    assert_equal expected, frame.decode_payload

    encoded = Tremula::Frame.encode(
      Tremula::Frame::TYPE_PUSH,
      6,
      Tremula::CBOR.encode(expected),
      flags: Tremula::Frame::FLAG_END_OF_STREAM
    )
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_13_response_set_tag_258
    raw = hex("12 00 0007 0000000f d90102826161fb3ff8000000000000")
    frame = Tremula::Frame.decode(raw)
    assert frame.response?
    assert_equal 7, frame.id
    decoded = frame.decode_payload
    assert_instance_of Set, decoded
    assert_equal Set["a", 1.5], decoded

    encoded = Tremula::Frame.encode(Tremula::Frame::TYPE_RESPONSE, 7, Tremula::CBOR.encode(Set["a", 1.5]))
    assert_equal to_hex(raw), to_hex(encoded)
  end

  def test_vector_14_response_time_tag_0
    raw = hex("12 00 0008 00000021 c0781e323032362d30312d30325430333a30343a30352e3030303030303030305a")
    frame = Tremula::Frame.decode(raw)
    assert frame.response?
    assert_equal 8, frame.id
    decoded = frame.decode_payload
    assert_instance_of Time, decoded
    assert_equal Time.utc(2026, 1, 2, 3, 4, 5), decoded

    encoded = Tremula::Frame.encode(Tremula::Frame::TYPE_RESPONSE, 8, Tremula::CBOR.encode(Time.utc(2026, 1, 2, 3, 4, 5)))
    assert_equal to_hex(raw), to_hex(encoded)
  end

  # --- Additional CBOR & Framing Edge Cases ---

  def test_cbor_integers_and_bounds
    values = [0, 1, 23, 24, 255, 256, 65_535, 65_536, 4_294_967_295, 4_294_967_296,
              (1 << 63) - 1, -1, -24, -25, -256, -65_536, -(1 << 63)]
    values.each do |v|
      assert_equal v, Tremula::CBOR.decode(Tremula::CBOR.encode(v))
    end

    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.encode(1 << 63) }
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.encode(-(1 << 63) - 1) }
    # Decode uint64 >= 2^63 must fail
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("1b 8000000000000000")) }
  end

  def test_cbor_floats_half_single_double
    # float16: 1.5 (0x3e00), -4.0 (0xc400), +0.0 (0x0000), subnormal 2^-24 (0x0001), +Inf (0x7c00), NaN (0x7e00)
    assert_equal 1.5, Tremula::CBOR.decode(hex("f9 3e00"))
    assert_equal(-4.0, Tremula::CBOR.decode(hex("f9 c400")))
    assert_equal 0.0, Tremula::CBOR.decode(hex("f9 0000"))
    assert_in_delta 2.0**-24, Tremula::CBOR.decode(hex("f9 0001")), 1e-12
    assert_equal Float::INFINITY, Tremula::CBOR.decode(hex("f9 7c00"))
    assert Tremula::CBOR.decode(hex("f9 7e00")).nan?

    # float32: 1.5
    assert_equal 1.5, Tremula::CBOR.decode(hex("fa 3fc00000"))

    # float64 round-trip
    assert_equal(-3.141592653589793, Tremula::CBOR.decode(Tremula::CBOR.encode(-3.141592653589793)))
  end

  def test_cbor_bytes_and_undefined_and_tag1_time
    # Undefined (0xf7) decodes as nil
    assert_nil Tremula::CBOR.decode(hex("f7"))

    # Bytes via Tremula::Bytes and Encoding::BINARY String
    raw_bin = "PH\x00\x00\x00\x01".b
    enc1 = Tremula::CBOR.encode(Tremula::Bytes.new(raw_bin))
    enc2 = Tremula::CBOR.encode(raw_bin)
    assert_equal enc1, enc2
    decoded = Tremula::CBOR.decode(enc1)
    assert_equal Encoding::BINARY, decoded.encoding
    assert_equal raw_bin, decoded
    assert_equal Tremula::Bytes.new(raw_bin), decoded

    # Tag 1 epoch integer and float
    t_int = Tremula::CBOR.decode(hex("c1 1a 69573605"))
    assert_equal Time.at(0x69573605).utc, t_int
    t_flt = Tremula::CBOR.decode(hex("c1 fb 41d26580b4800000"))
    assert_instance_of Time, t_flt
  end

  def test_cbor_rejections
    # Indefinite array
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("9f ff")) }
    # Indefinite text
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("7f ff")) }
    # Unsupported tag (tag 2)
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("c2 41 01")) }
    # Trailing garbage
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("f5 f6")) }
    # Duplicate map keys {"a": 1, "a": 2}
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("a2 6161 01 6161 02")) }
    # Non-text map key {1: "a"}
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("a1 01 6161")) }
    # Invalid UTF-8 text
    assert_raises(Tremula::ProtocolError) { Tremula::CBOR.decode(hex("62 ff fe")) }
  end

  def test_frame_header_validation
    # Bad version (2)
    assert_raises(Tremula::ProtocolError) { Tremula::Frame.decode(hex("21 00 0001 00000001 f5")) }
    # Unknown type (5)
    assert_raises(Tremula::ProtocolError) { Tremula::Frame.decode(hex("15 00 0001 00000001 f5")) }
    # Disallowed flag on Response (NO_REPLY)
    assert_raises(Tremula::ProtocolError) { Tremula::Frame.decode(hex("12 01 0001 00000001 f5")) }
    # NO_REPLY with non-zero id
    assert_raises(Tremula::ProtocolError) { Tremula::Frame.decode(hex("11 01 0001 00000001 f5")) }
    # Normal request with id 0
    assert_raises(Tremula::ProtocolError) { Tremula::Frame.decode(hex("11 00 0000 00000001 f5")) }
  end
end
