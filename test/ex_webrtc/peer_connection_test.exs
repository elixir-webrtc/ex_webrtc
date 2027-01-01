defmodule ExWebRTC.PeerConnectionTest do
  use ExUnit.Case, async: true

  import ExWebRTC.Support.TestUtils

  alias ExWebRTC.{
    RTPTransceiver,
    RTPSender,
    MediaStreamTrack,
    PeerConnection,
    RTPCodecParameters,
    SessionDescription,
    Utils
  }

  {_pkey, cert} = ExDTLS.generate_key_cert()

  @fingerprint cert
               |> ExDTLS.get_cert_fingerprint()
               |> Utils.hex_dump()

  @audio_mline ExSDP.Media.new("audio", 9, "UDP/TLS/RTP/SAVPF", [108])
               |> ExSDP.add_attributes([:rtcp_mux, :sendrecv])
               |> ExSDP.add_attributes(
                 setup: :active,
                 mid: "0",
                 ice_ufrag: "someufrag",
                 ice_pwd: "somepwd",
                 fingerprint: {:sha256, @fingerprint}
               )

  @video_mline ExSDP.Media.new("video", 9, "UDP/TLS/RTP/SAVPF", [96])
               |> ExSDP.add_attribute([:rtcp_mux, :sendrecv])
               |> ExSDP.add_attributes(
                 setup: :active,
                 mid: "1",
                 ice_ufrag: "someufrag",
                 ice_pwd: "somepwd",
                 fingerprint: {:sha256, @fingerprint}
               )

  @rid_uri "urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id"
  @mid_uri "urn:ietf:params:rtp-hdrext:sdes:mid"
  @twcc_uri "http://www.ietf.org/id/draft-holmer-rmcat-transport-wide-cc-extensions-01"

  # NOTIFICATION TESTS

  # Most notifications are tested in API TESTS.
  # Here, we only put those test cases that are hard to
  # classify into other category.

  describe "negotiation needed" do
    test "is not fired when adding transceiver during negotiation" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, _tr} = PeerConnection.add_transceiver(pc, :audio)
      assert_receive {:ex_webrtc, ^pc, :negotiation_needed}
      {:ok, offer} = PeerConnection.create_offer(pc)
      :ok = PeerConnection.set_local_description(pc, offer)
      {:ok, _tr} = PeerConnection.add_transceiver(pc, :audio)

      {:ok, pc2} = PeerConnection.start_link()
      :ok = PeerConnection.set_remote_description(pc2, offer)
      {:ok, _tr} = PeerConnection.add_transceiver(pc2, :audio)

      # we do this refute_receive here, instead of after
      # adding the second audio transceiver on pc to save time
      refute_receive {:ex_webrtc, ^pc, :negotiation_needed}
      refute_receive {:ex_webrtc, ^pc2, :negotiation_needed}, 0

      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)
      :ok = PeerConnection.set_remote_description(pc, answer)

      assert_receive {:ex_webrtc, ^pc2, :negotiation_needed}
      assert_receive {:ex_webrtc, ^pc, :negotiation_needed}
    end

    test "is not fired after successful negotiation" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      {:ok, _tr} = PeerConnection.add_transceiver(pc, :audio)
      assert_receive {:ex_webrtc, ^pc, :negotiation_needed}

      :ok = negotiate(pc, pc2)

      refute_receive {:ex_webrtc, ^pc2, :negotiation_needed}
      refute_receive {:ex_webrtc, ^pc, :negotiation_needed}, 0
    end
  end

  test "signaling state change" do
    {:ok, pc1} = PeerConnection.start_link()
    assert_receive {:ex_webrtc, ^pc1, {:signaling_state_change, :stable}}

    {:ok, _} = PeerConnection.add_transceiver(pc1, :audio)
    {:ok, offer} = PeerConnection.create_offer(pc1)
    :ok = PeerConnection.set_local_description(pc1, offer)
    assert_receive {:ex_webrtc, ^pc1, {:signaling_state_change, :have_local_offer}}

    {:ok, pc2} = PeerConnection.start_link()
    assert_receive {:ex_webrtc, ^pc2, {:signaling_state_change, :stable}}

    :ok = PeerConnection.set_remote_description(pc2, offer)
    assert_receive {:ex_webrtc, ^pc2, {:signaling_state_change, :have_remote_offer}}

    {:ok, answer} = PeerConnection.create_answer(pc2)
    :ok = PeerConnection.set_local_description(pc2, answer)
    assert_receive {:ex_webrtc, ^pc2, {:signaling_state_change, :stable}}

    :ok = PeerConnection.set_remote_description(pc1, answer)
    assert_receive {:ex_webrtc, ^pc1, {:signaling_state_change, :stable}}
  end

  test "connection state change" do
    {:ok, pc1} = PeerConnection.start_link()
    assert_receive {:ex_webrtc, ^pc1, {:connection_state_change, :new}}
    {:ok, _} = PeerConnection.add_transceiver(pc1, :audio)
    {:ok, offer} = PeerConnection.create_offer(pc1)
    :ok = PeerConnection.set_local_description(pc1, offer)

    {:ok, pc2} = PeerConnection.start_link()
    assert_receive {:ex_webrtc, ^pc2, {:connection_state_change, :new}}
    :ok = PeerConnection.set_remote_description(pc2, offer)
    {:ok, answer} = PeerConnection.create_answer(pc2)
    :ok = PeerConnection.set_local_description(pc2, answer)

    :ok = PeerConnection.set_remote_description(pc1, answer)

    assert :ok ==
             check_connection_state_change(
               pc1,
               pc2,
               %{
                 connecting_recv: false,
                 connected_recv: false
               },
               %{
                 connecting_recv: false,
                 connected_recv: false
               }
             )
  end

  defp check_connection_state_change(
         _pc1,
         _pc2,
         %{
           connecting_recv: true,
           connected_recv: true
         },
         %{
           connecting_recv: true,
           connected_recv: true
         }
       ),
       do: :ok

  defp check_connection_state_change(pc1, pc2, pc1_states, pc2_states) do
    receive do
      {:ex_webrtc, ^pc1, {:ice_candidate, cand}} ->
        :ok = PeerConnection.add_ice_candidate(pc2, cand)
        check_connection_state_change(pc1, pc2, pc1_states, pc2_states)

      {:ex_webrtc, ^pc2, {:ice_candidate, cand}} ->
        :ok = PeerConnection.add_ice_candidate(pc1, cand)
        check_connection_state_change(pc1, pc2, pc1_states, pc2_states)

      {:ex_webrtc, ^pc1, {:connection_state_change, :connecting}}
      when pc1_states.connecting_recv == false and pc1_states.connected_recv == false ->
        check_connection_state_change(pc1, pc2, %{pc1_states | connecting_recv: true}, pc2_states)

      {:ex_webrtc, ^pc1, {:connection_state_change, :connecting}} = msg ->
        raise "Unexpectedly received: #{inspect(msg)}, when pc_states is: #{inspect(pc1_states)}"

      {:ex_webrtc, ^pc2, {:connection_state_change, :connecting}}
      when pc2_states.connecting_recv == false and pc2_states.connected_recv == false ->
        check_connection_state_change(pc1, pc2, pc1_states, %{pc2_states | connecting_recv: true})

      {:ex_webrtc, ^pc2, {:connection_state_change, :connecting}} = msg ->
        raise "Unexpectedly received: #{inspect(msg)}, when pc_states is: #{inspect(pc2_states)}"

      {:ex_webrtc, ^pc1, {:connection_state_change, :connected}}
      when pc1_states.connecting_recv == true and pc1_states.connected_recv == false ->
        check_connection_state_change(pc1, pc2, %{pc1_states | connected_recv: true}, pc2_states)

      {:ex_webrtc, ^pc1, {:connection_state_change, :connected}} = msg ->
        raise "Unexpectedly received: #{inspect(msg)}, when pc_states is: #{inspect(pc1_states)}"

      {:ex_webrtc, ^pc2, {:connection_state_change, :connected}}
      when pc2_states.connecting_recv == true and pc2_states.connected_recv == false ->
        check_connection_state_change(pc1, pc2, pc1_states, %{pc2_states | connected_recv: true})

      {:ex_webrtc, ^pc2, {:connection_state_change, :connected}} = msg ->
        raise "Unexpectedly received: #{inspect(msg)}, when pc_states is: #{inspect(pc2_states)}"

      {:ex_webrtc, ^pc1, {:connection_state_change, _state}} = msg ->
        raise "Unexpectedly received: #{inspect(msg)}, when pc_states is: #{inspect(pc1_states)}"

      {:ex_webrtc, ^pc2, {:connection_state_change, _state}} = msg ->
        raise "Unexpectedly received: #{inspect(msg)}, when pc_states is: #{inspect(pc2_states)}"
    end
  end

  # API TESTS

  test "controlling process" do
    test_pid = self()

    task =
      Task.async(fn ->
        # The first notifications are sent in PeerConnection's init callback -
        # assert they will land in the outer process.
        {:ok, pid} = PeerConnection.start_link(controlling_process: test_pid)
        # From now, all notifications should land in the inner process.
        assert :ok = PeerConnection.controlling_process(pid, self())
        {:ok, _tr} = PeerConnection.add_transceiver(pid, :audio)
        assert_receive {:ex_webrtc, _pid, :negotiation_needed}
        :ok
      end)

    assert_receive {:ex_webrtc, _pid, {:connection_state_change, :new}}

    assert Task.await(task) == :ok
  end

  test "set_sender_codec/3" do
    {:ok, pc1} = PeerConnection.start_link()
    {:ok, pc2} = PeerConnection.start_link()
    {:ok, tr} = PeerConnection.add_transceiver(pc1, :video)

    {_rtx_codecs, media_codecs} = Utils.split_rtx_codecs(tr.codecs)

    assert {:error, :invalid_sender_id} =
             PeerConnection.set_sender_codec(pc1, "invalid_id", List.last(media_codecs))

    :ok = PeerConnection.set_transceiver_direction(pc1, tr.id, :recvonly)

    assert {:error, :invalid_transceiver_direction} =
             PeerConnection.set_sender_codec(pc1, tr.sender.id, List.last(media_codecs))

    # reset transceiver direction
    :ok = PeerConnection.set_transceiver_direction(pc1, tr.id, :sendrecv)

    # setting codec before negotiation should fail
    assert {:error, :invalid_codec} =
             PeerConnection.set_sender_codec(pc1, tr.sender.id, List.last(media_codecs))

    :ok = negotiate(pc1, pc2)

    assert :ok = PeerConnection.set_sender_codec(pc1, tr.sender.id, List.last(media_codecs))
  end

  test "send_rtp/4" do
    {:ok, pc1} = PeerConnection.start_link()
    {:ok, pc2} = PeerConnection.start_link()
    track = MediaStreamTrack.new(:audio)
    {:ok, _sender} = PeerConnection.add_track(pc1, track)
    :ok = negotiate(pc1, pc2)
    :ok = connect(pc1, pc2)

    config = PeerConnection.get_configuration(pc1)
    negotiated_ext_ids = Enum.map(config.audio_extensions ++ config.video_extensions, & &1.id)
    non_negotiated_ext_id = Enum.random(Enum.to_list(1..255) -- negotiated_ext_ids)

    payload = <<3, 2, 5>>
    non_negotiated_ext = %ExRTP.Packet.Extension{id: non_negotiated_ext_id, data: "0"}
    packet = payload |> ExRTP.Packet.new() |> ExRTP.Packet.add_extension(non_negotiated_ext)

    # Try to send data using correct track id.
    # Assert that pc2 received this data and send_rtp didn't modify some of the fields.
    :ok = PeerConnection.send_rtp(pc1, track.id, packet)
    assert_receive {:ex_webrtc, ^pc2, {:rtp, _track_id, nil, recv_packet}}
    assert recv_packet.payload == packet.payload
    assert recv_packet.sequence_number == packet.sequence_number
    assert recv_packet.timestamp == packet.timestamp
    assert non_negotiated_ext not in recv_packet.extensions

    # Try to send data using invalid track id.
    # Assert that pc1 is still alive and pc2 didn't receive this data.
    :ok = PeerConnection.send_rtp(pc1, track.id + 1, packet)
    assert Process.alive?(pc1) == true
    refute_receive {:ex_webrtc, ^pc2, {:rtp, _track_id, _packet}}
  end

  test "get_all_running/0" do
    {:ok, pc1} = PeerConnection.start()
    {:ok, pc2} = PeerConnection.start()

    expected = MapSet.new([pc1, pc2])
    all = PeerConnection.get_all_running() |> MapSet.new()

    # Because we are running tests asynchronously,
    # we can't compare `all` and `expected` with `==`.
    assert MapSet.subset?(expected, all)

    :ok = PeerConnection.stop(pc1)
    all = PeerConnection.get_all_running() |> MapSet.new()

    refute MapSet.member?(all, pc1)
    assert MapSet.member?(all, pc2)

    :ok = PeerConnection.stop(pc2)
  end

  test "get_dtls_transport_state/1" do
    {:ok, pc} = PeerConnection.start_link()
    assert PeerConnection.get_dtls_transport_state(pc) == :new
  end

  test "uses provided key_cert for the DTLS fingerprint in SDP" do
    {_pkey, cert} = key_cert = ExDTLS.generate_key_cert()
    expected = cert |> ExDTLS.get_cert_fingerprint() |> Utils.hex_dump()

    {:ok, pc} = PeerConnection.start_link(key_cert: key_cert)
    {:ok, _tr} = PeerConnection.add_transceiver(pc, :audio)
    {:ok, offer} = PeerConnection.create_offer(pc)

    [audio] = ExSDP.parse!(offer.sdp).media
    assert {:fingerprint, {:sha256, ^expected}} = ExSDP.get_attribute(audio, :fingerprint)
  end

  describe "get_local_description/1" do
    test "includes ICE candidates" do
      {:ok, pc} = PeerConnection.start()
      {:ok, _tr} = PeerConnection.add_transceiver(pc, :audio)
      {:ok, _tr} = PeerConnection.add_transceiver(pc, :video)
      {:ok, offer} = PeerConnection.create_offer(pc)
      :ok = PeerConnection.set_local_description(pc, offer)

      assert_receive {:ex_webrtc, _from, {:ice_candidate, cand}}
      desc = PeerConnection.get_local_description(pc)

      assert desc != nil

      sdp = ExSDP.parse!(desc.sdp)
      [audio_mline, video_mline] = sdp.media
      "candidate:" <> candidate = cand.candidate

      assert {"candidate", candidate} in ExSDP.get_attributes(audio_mline, "candidate")
      # candidates should only be present in the first m-line
      assert [] == ExSDP.get_attributes(video_mline, "candidate")
    end
  end

  describe "set_remote_description/2" do
    test "MID" do
      {:ok, pc} = PeerConnection.start_link()

      raw_sdp = ExSDP.new()

      mline = ExSDP.add_attribute(@audio_mline, {:mid, "1"})
      sdp = ExSDP.add_media(raw_sdp, mline) |> to_string()
      offer = %SessionDescription{type: :offer, sdp: sdp}
      assert {:error, :duplicated_mid} = PeerConnection.set_remote_description(pc, offer)

      mline = ExSDP.delete_attribute(@audio_mline, :mid)
      sdp = ExSDP.add_media(raw_sdp, mline) |> to_string()
      offer = %SessionDescription{type: :offer, sdp: sdp}
      assert {:error, :missing_mid} = PeerConnection.set_remote_description(pc, offer)
    end

    test "BUNDLE group" do
      {:ok, pc} = PeerConnection.start_link()

      rejected_mline =
        %ExSDP.Media{@audio_mline | port: 0}
        |> ExSDP.delete_attribute(:mid)
        |> ExSDP.add_attribute({:mid, "2"})

      sdp = ExSDP.add_media(ExSDP.new(), [@audio_mline, @video_mline, rejected_mline])

      [
        {[], {:error, :missing_bundle_group}},
        {[%ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0]}],
         {:error, :non_exhaustive_bundle_group}},
        {[
           %ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]},
           %ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]}
         ], {:error, :multiple_bundle_groups}},
        {[%ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]}], :ok},
        {[
           %ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]},
           %ExSDP.Attribute.Group{semantics: "LS", mids: [0, 1]}
         ], :ok}
      ]
      |> Enum.each(fn {groups, expected_result} ->
        sdp = ExSDP.add_attributes(sdp, groups) |> to_string()
        offer = %SessionDescription{type: :offer, sdp: sdp}
        assert expected_result == PeerConnection.set_remote_description(pc, offer)
      end)
    end

    test "ICE credentials" do
      {:ok, pc} = PeerConnection.start_link()

      raw_sdp = ExSDP.new()

      audio_mline = ExSDP.delete_attributes(@audio_mline, [:ice_ufrag, :ice_pwd])
      video_mline = ExSDP.delete_attributes(@video_mline, [:ice_ufrag, :ice_pwd])

      [
        {{nil, nil}, {"someufrag", "somepwd"}, {"someufrag", "somepwd"}, :ok},
        {{"someufrag", "somepwd"}, {"someufrag", "somepwd"}, {nil, nil}, :ok},
        {{"someufrag", "somepwd"}, {nil, nil}, {nil, nil}, :ok},
        {{"someufrag", "somepwd"}, {"someufrag", nil}, {nil, "somepwd"}, :ok},
        {{nil, nil}, {"someufrag", "somepwd"}, {nil, nil}, {:error, :missing_ice_credentials}},
        {{nil, nil}, {"someufrag", "somepwd"}, {"someufrag", nil}, {:error, :missing_ice_pwd}},
        {{nil, nil}, {"someufrag", "somepwd"}, {nil, "somepwd"}, {:error, :missing_ice_ufrag}},
        {{nil, nil}, {nil, nil}, {nil, nil}, {:error, :missing_ice_credentials}},
        {{nil, nil}, {"someufrag", "somepwd"}, {"someufrag", "someotherpwd"},
         {:error, :conflicting_ice_credentials}}
      ]
      |> Enum.each(fn {{s_ufrag, s_pwd}, {a_ufrag, a_pwd}, {v_ufrag, v_pwd}, expected_result} ->
        audio_mline =
          if a_ufrag do
            ExSDP.add_attribute(audio_mline, {:ice_ufrag, a_ufrag})
          else
            audio_mline
          end

        audio_mline =
          if a_pwd do
            ExSDP.add_attribute(audio_mline, {:ice_pwd, a_pwd})
          else
            audio_mline
          end

        video_mline =
          if v_ufrag do
            ExSDP.add_attribute(video_mline, {:ice_ufrag, v_ufrag})
          else
            video_mline
          end

        video_mline =
          if v_pwd do
            ExSDP.add_attribute(video_mline, {:ice_pwd, v_pwd})
          else
            video_mline
          end

        sdp =
          ExSDP.add_attribute(raw_sdp, %ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]})

        sdp =
          if s_ufrag do
            ExSDP.add_attribute(sdp, {:ice_ufrag, s_ufrag})
          else
            sdp
          end

        sdp =
          if s_pwd do
            ExSDP.add_attribute(sdp, {:ice_pwd, s_pwd})
          else
            sdp
          end

        sdp =
          sdp
          |> ExSDP.add_media([audio_mline, video_mline])
          |> to_string()

        offer = %SessionDescription{type: :offer, sdp: sdp}

        assert expected_result == PeerConnection.set_remote_description(pc, offer)
      end)
    end

    test "cert fingerprint" do
      {:ok, pc} = PeerConnection.start_link()
      raw_sdp = ExSDP.new()

      audio_mline = ExSDP.delete_attribute(@audio_mline, :fingerprint)
      video_mline = ExSDP.delete_attribute(@video_mline, :fingerprint)

      [
        {{:sha256, @fingerprint}, {:sha256, @fingerprint}, {:sha256, @fingerprint}, :ok},
        {{:sha256, @fingerprint}, nil, nil, :ok},
        {nil, {:sha256, @fingerprint}, {:sha256, @fingerprint}, :ok},
        {{:sha256, @fingerprint}, nil, {:sha256, @fingerprint},
         {:error, :missing_cert_fingerprint}},
        {nil, {:sha256, @fingerprint}, nil, {:error, :missing_cert_fingerprint}},
        {nil, {:sha256, @fingerprint}, {:sha1, @fingerprint},
         {:error, :conflicting_cert_fingerprints}},
        {nil, {:sha1, @fingerprint}, {:sha1, @fingerprint},
         {:error, :unsupported_cert_fingerprint_hash_function}}
      ]
      |> Enum.each(fn {s_fingerprint, a_fingerprint, v_fingerprint, expected_result} ->
        audio_mline =
          if a_fingerprint do
            ExSDP.add_attribute(audio_mline, {:fingerprint, a_fingerprint})
          else
            audio_mline
          end

        video_mline =
          if v_fingerprint do
            ExSDP.add_attribute(video_mline, {:fingerprint, v_fingerprint})
          else
            video_mline
          end

        sdp =
          ExSDP.add_attribute(raw_sdp, %ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]})

        sdp =
          if s_fingerprint do
            ExSDP.add_attribute(sdp, {:fingerprint, s_fingerprint})
          else
            sdp
          end

        sdp =
          sdp
          |> ExSDP.add_media([audio_mline, video_mline])
          |> to_string()

        offer = %SessionDescription{type: :offer, sdp: sdp}

        assert expected_result == PeerConnection.set_remote_description(pc, offer)
      end)
    end

    test "mline rejected" do
      {:ok, pc} = PeerConnection.start_link()

      {:ok, _sender} = PeerConnection.add_track(pc, MediaStreamTrack.new(:video))
      {:ok, _sender} = PeerConnection.add_track(pc, MediaStreamTrack.new(:audio))
      {:ok, offer} = PeerConnection.create_offer(pc)
      :ok = PeerConnection.set_local_description(pc, offer)

      # first m-line is rejected, which means:
      # - ice ufrag and passwd are random (thats what Chromium seems to do)
      # - no rtcp_mux (thats what Firefox does)
      sdp =
        """
        v=0
        o=- 4455712322662451611 2 IN IP4 127.0.0.1
        s=-
        t=0 0
        a=group:BUNDLE 1
        a=extmap-allow-mixed
        a=msid-semantic: WMS
        m=video 0 UDP/TLS/RTP/SAVPF 0
        c=IN IP4 0.0.0.0
        a=rtcp:9 IN IP4 0.0.0.0
        a=ice-ufrag:oIRa
        a=ice-pwd:10rPa8NrMCm602mt1OVkUHJs
        a=ice-options:trickle
        a=fingerprint:sha-256 C8:06:34:28:7C:5B:55:00:42:61:54:D2:84:29:B5:07:3D:9A:6C:5C:C6:79:B1:B0:A8:12:30:AD:26:36:93:45
        a=setup:active
        a=mid:0
        a=sendonly
        m=audio 9 UDP/TLS/RTP/SAVPF 111
        c=IN IP4 0.0.0.0
        a=rtcp:9 IN IP4 0.0.0.0
        a=ice-ufrag:Anyh
        a=ice-pwd:cdaU0jbHlOTf98BNTRoZxMo1
        a=ice-options:trickle
        a=fingerprint:sha-256 C8:06:34:28:7C:5B:55:00:42:61:54:D2:84:29:B5:07:3D:9A:6C:5C:C6:79:B1:B0:A8:12:30:AD:26:36:93:45
        a=setup:active
        a=mid:1
        a=recvonly
        a=rtcp-mux
        a=rtpmap:111 opus/48000/2
        a=rtcp-fb:111 transport-cc
        a=fmtp:111 minptime=10;useinbandfec=1
        """

      answer = %SessionDescription{type: :answer, sdp: sdp}

      assert :ok = PeerConnection.set_remote_description(pc, answer)
    end

    test "answer with unknown fmtp params" do
      {pc1, pc2} = start_h264_peer_connections()

      {:ok, offer} = PeerConnection.create_offer(pc1)
      :ok = PeerConnection.set_local_description(pc1, offer)
      :ok = PeerConnection.set_remote_description(pc2, offer)
      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)

      answer = %{answer | sdp: add_unknown_h264_fmtp_param(answer.sdp)}
      :ok = PeerConnection.set_remote_description(pc1, answer)

      assert [%RTPTransceiver{codecs: codecs, sender: sender}] =
               PeerConnection.get_transceivers(pc1)

      assert [%RTPCodecParameters{mime_type: "video/H264"} | _] = codecs
      assert %RTPCodecParameters{mime_type: "video/H264"} = sender.codec
    end

    test "offer with unknown fmtp params" do
      # use a different payload type on the answerer, so that matching
      # the remote codec has to go through the payload-type-agnostic path
      {pc1, pc2} = start_h264_peer_connections(120)

      {:ok, offer} = PeerConnection.create_offer(pc1)
      :ok = PeerConnection.set_local_description(pc1, offer)

      offer = %{offer | sdp: add_unknown_h264_fmtp_param(offer.sdp)}
      :ok = PeerConnection.set_remote_description(pc2, offer)

      assert [%RTPTransceiver{codecs: codecs}] = PeerConnection.get_transceivers(pc2)
      assert [%RTPCodecParameters{mime_type: "video/H264"} | _] = codecs

      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)
      :ok = PeerConnection.set_remote_description(pc1, answer)

      assert [%RTPTransceiver{codecs: [%RTPCodecParameters{mime_type: "video/H264"} | _]}] =
               PeerConnection.get_transceivers(pc1)
    end
  end

  # Only one H264 variant, so that the transceiver ends up with no codecs
  # (instead of falling back to another variant) when matching fails.
  defp start_h264_peer_connections(pc2_payload_type \\ nil) do
    h264 =
      Enum.find(
        PeerConnection.Configuration.default_video_codecs(),
        &(&1.mime_type == "video/H264")
      )

    pc2_h264 =
      case pc2_payload_type do
        nil ->
          h264

        pt ->
          %{h264 | payload_type: pt, sdp_fmtp_line: %{h264.sdp_fmtp_line | pt: pt}}
      end

    {:ok, pc1} = PeerConnection.start_link(video_codecs: [h264])
    {:ok, pc2} = PeerConnection.start_link(video_codecs: [pc2_h264])

    {:ok, _tr} =
      PeerConnection.add_transceiver(pc1, MediaStreamTrack.new(:video), direction: :sendonly)

    {pc1, pc2}
  end

  # Edits the SDP as text, because ExSDP doesn't serialize unknown fmtp params.
  defp add_unknown_h264_fmtp_param(sdp) do
    new_sdp =
      String.replace(
        sdp,
        ~r/(a=fmtp:\d+ [^\r\n]*profile-level-id=[^\r\n]+)/,
        "\\1;x-google-start-bitrate=1500"
      )

    # make sure the SDP was actually modified
    assert new_sdp != sdp
    new_sdp
  end

  describe "add_transceiver/3" do
    test "with kind" do
      {:ok, pc} = PeerConnection.start_link()

      {:ok, %RTPTransceiver{current_direction: nil, direction: :sendrecv, kind: :audio} = tr1} =
        PeerConnection.add_transceiver(pc, :audio)

      assert_receive {:ex_webrtc, ^pc, :negotiation_needed}

      {:ok, %RTPTransceiver{current_direction: nil, direction: :sendrecv, kind: :video} = tr2} =
        PeerConnection.add_transceiver(pc, :video)

      refute_receive {:ex_webrtc, ^pc, :negotiation_needed}
      assert [tr1, tr2] == PeerConnection.get_transceivers(pc)
    end

    test "with track" do
      {:ok, pc} = PeerConnection.start_link()
      track = MediaStreamTrack.new(:video)

      {:ok, %RTPTransceiver{current_direction: nil, direction: :sendrecv, kind: :video} = tr} =
        PeerConnection.add_transceiver(pc, track)

      assert_receive {:ex_webrtc, ^pc, :negotiation_needed}
      assert [tr] == PeerConnection.get_transceivers(pc)
    end

    test "with direction" do
      {:ok, pc} = PeerConnection.start_link()

      {:ok, %RTPTransceiver{current_direction: nil, direction: :recvonly, kind: :audio} = tr} =
        PeerConnection.add_transceiver(pc, :audio, direction: :recvonly)

      assert [tr] == PeerConnection.get_transceivers(pc)
    end
  end

  describe "set_transceiver_direction/3" do
    test "as offerer" do
      # When current local description is of type offer,
      # some changes in the direction does not require renegotiation
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc1, :audio)
      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}
      :ok = negotiate(pc1, pc2)
      :ok = PeerConnection.set_transceiver_direction(pc1, tr.id, :sendonly)
      refute_receive {:ex_webrtc, ^pc1, :negotiation_needed}
      :ok = PeerConnection.set_transceiver_direction(pc1, tr.id, :recvonly)
      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}
    end

    test "as answerer" do
      # When current local description is of type answer,
      # every change in the direction requires renegotiation.
      # Here, we check two cases: recvonly -> sendrecv, sendrecv -> recvonly
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      {:ok, _tr} = PeerConnection.add_transceiver(pc1, :audio)
      :ok = negotiate(pc1, pc2)
      [tr] = PeerConnection.get_transceivers(pc2)
      :ok = PeerConnection.set_transceiver_direction(pc2, tr.id, :sendrecv)
      assert_receive {:ex_webrtc, ^pc2, :negotiation_needed}
      :ok = negotiate(pc1, pc2)
      :ok = PeerConnection.set_transceiver_direction(pc2, tr.id, :recvonly)
      assert_receive {:ex_webrtc, ^pc2, :negotiation_needed}
    end

    test "with invalid transceiver id" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc, :audio)

      assert {:error, :invalid_transceiver_id} ==
               PeerConnection.set_transceiver_direction(pc, tr.id + 1, :recvonly)
    end
  end

  describe "stop_transceiver/2" do
    test "before the first offer" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc1, :audio)
      :ok = PeerConnection.stop_transceiver(pc1, tr.id)
      assert_receive {:ex_webrtc, ^pc1, {:track_ended, track_id}}
      assert tr.receiver.track.id == track_id
      {:ok, offer} = PeerConnection.create_offer(pc1)
      sdp = ExSDP.parse!(offer.sdp)
      assert sdp.media == []
    end

    test "after remote offer" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()

      PeerConnection.add_transceiver(pc1, :video)
      {:ok, offer} = PeerConnection.create_offer(pc1)
      :ok = PeerConnection.set_local_description(pc1, offer)

      :ok = PeerConnection.set_remote_description(pc2, offer)
      [tr] = PeerConnection.get_transceivers(pc2)
      :ok = PeerConnection.stop_transceiver(pc2, tr.id)

      assert [
               %RTPTransceiver{
                 current_direction: nil,
                 direction: :inactive,
                 stopping: true,
                 stopped: false
               }
             ] = PeerConnection.get_transceivers(pc2)

      {:ok, answer} = PeerConnection.create_answer(pc2)
      [video] = ExSDP.parse!(answer.sdp).media
      assert video.port == 9

      :ok = PeerConnection.set_local_description(pc2, answer)
      :ok = PeerConnection.set_remote_description(pc1, answer)

      assert_receive {:ex_webrtc, ^pc2, :negotiation_needed}

      # Ensure transceiver is removed after renegotiation

      {:ok, offer2} = PeerConnection.create_offer(pc2)
      :ok = PeerConnection.set_local_description(pc2, offer2)
      [new_video] = ExSDP.parse!(offer2.sdp).media
      assert new_video.port == 0

      assert [
               %RTPTransceiver{
                 current_direction: :inactive,
                 direction: :inactive,
                 stopping: true,
                 stopped: false
               }
             ] = PeerConnection.get_transceivers(pc2)

      :ok = PeerConnection.set_remote_description(pc1, offer2)
      {:ok, answer2} = PeerConnection.create_answer(pc1)

      :ok = PeerConnection.set_remote_description(pc2, answer2)
      assert [] = PeerConnection.get_transceivers(pc2)
    end

    test "with renegotiation" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc1, :audio)

      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}

      :ok = negotiate(pc1, pc2)

      :ok = PeerConnection.stop_transceiver(pc1, tr.id)

      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}
      assert_receive {:ex_webrtc, ^pc1, {:track_ended, track_id}}
      assert tr.receiver.track.id == track_id

      assert [
               %RTPTransceiver{
                 current_direction: :sendonly,
                 direction: :inactive,
                 stopping: true,
                 stopped: false
               }
             ] = PeerConnection.get_transceivers(pc1)

      {:ok, offer} = PeerConnection.create_offer(pc1)
      :ok = PeerConnection.set_local_description(pc1, offer)

      # nothing should change
      assert [
               %RTPTransceiver{
                 current_direction: :sendonly,
                 direction: :inactive,
                 stopping: true,
                 stopped: false
               }
             ] = PeerConnection.get_transceivers(pc1)

      # on the remote side, transceiver should be stopped
      # immediately after setting remote description
      :ok = PeerConnection.set_remote_description(pc2, offer)

      assert_receive {:ex_webrtc, ^pc2, {:track_ended, _track_id}}

      assert [
               %RTPTransceiver{
                 current_direction: nil,
                 direction: :inactive,
                 stopping: false,
                 stopped: true
               }
             ] = PeerConnection.get_transceivers(pc2)

      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)

      assert [] == PeerConnection.get_transceivers(pc2)

      :ok = PeerConnection.set_remote_description(pc1, answer)

      assert [] == PeerConnection.get_transceivers(pc1)

      # renegotiate without changes
      {:ok, offer} = PeerConnection.create_offer(pc1)
      sdp = ExSDP.parse!(offer.sdp)
      assert Enum.count(sdp.media) == 1

      :ok = PeerConnection.set_local_description(pc1, offer)
      assert [] == PeerConnection.get_transceivers(pc1)

      # on setting remote description, a stopped transceiver
      # should be created and on setting local description
      # it should be removed
      :ok = PeerConnection.set_remote_description(pc2, offer)

      [
        %RTPTransceiver{
          current_direction: nil,
          direction: :inactive,
          stopped: true,
          stopping: false
        }
      ] = PeerConnection.get_transceivers(pc2)

      {:ok, answer} = PeerConnection.create_answer(pc2)
      sdp = ExSDP.parse!(answer.sdp)
      assert Enum.count(sdp.media) == 1

      :ok = PeerConnection.set_local_description(pc2, answer)
      assert [] == PeerConnection.get_transceivers(pc2)

      :ok = PeerConnection.set_remote_description(pc1, answer)
      assert [] == PeerConnection.get_transceivers(pc1)
    end

    test "with invalid transceiver id" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc, :audio)
      assert {:error, :invalid_transceiver_id} == PeerConnection.stop_transceiver(pc, tr.id + 1)
    end
  end

  describe "add_track/2" do
    test "with no available transceivers" do
      {:ok, pc} = PeerConnection.start_link()
      track = MediaStreamTrack.new(:audio)

      assert {:ok, sender} = PeerConnection.add_track(pc, track)
      assert_receive {:ex_webrtc, ^pc, :negotiation_needed}
      assert sender.track == track

      assert [transceiver] = PeerConnection.get_transceivers(pc)
      assert %RTPTransceiver{sender: ^sender, direction: :sendrecv} = transceiver
    end

    test "with transceiver available" do
      {:ok, tmp_pc} = PeerConnection.start_link()
      {:ok, _tr} = PeerConnection.add_transceiver(tmp_pc, :audio, direction: :sendonly)
      {:ok, offer} = PeerConnection.create_offer(tmp_pc)

      {:ok, pc} = PeerConnection.start_link()
      :ok = PeerConnection.set_remote_description(pc, offer)
      {:ok, answer} = PeerConnection.create_answer(pc)
      :ok = PeerConnection.set_local_description(pc, answer)

      assert [
               %RTPTransceiver{
                 current_direction: :recvonly,
                 sender: %RTPSender{track: nil}
               }
             ] = PeerConnection.get_transceivers(pc)

      track = MediaStreamTrack.new(:audio)
      assert {:ok, sender} = PeerConnection.add_track(pc, track)
      assert sender.track == track

      assert [transceiver] = PeerConnection.get_transceivers(pc)
      assert %RTPTransceiver{sender: ^sender, direction: :sendrecv} = transceiver
    end

    test "won't choose inappropriate transceiver" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc, MediaStreamTrack.new(:audio))

      track = MediaStreamTrack.new(:audio)
      assert {:ok, sender} = PeerConnection.add_track(pc, track)
      assert sender.track == track

      assert [^tr, transceiver] = PeerConnection.get_transceivers(pc)
      assert %RTPTransceiver{sender: ^sender, direction: :sendrecv} = transceiver
    end

    test "track notification" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      audio_track = MediaStreamTrack.new(:audio)

      {:ok, _tr} = PeerConnection.add_track(pc1, audio_track)

      {:ok, offer} = PeerConnection.create_offer(pc1)
      :ok = PeerConnection.set_local_description(pc1, offer)
      :ok = PeerConnection.set_remote_description(pc2, offer)
      assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{kind: :audio}}}

      # assert that re-setting offer does not emit track event again
      :ok = PeerConnection.set_remote_description(pc2, offer)
      refute_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{}}}

      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)
      :ok = PeerConnection.set_remote_description(pc1, answer)

      # assert that after renegotiation, we only notify about a new track
      video_track = MediaStreamTrack.new(:video)
      {:ok, _tr} = PeerConnection.add_track(pc1, video_track)
      :ok = negotiate(pc1, pc2)
      assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{kind: :video}}}
      refute_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{}}}
    end

    test "with media stream" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()

      # only track2 is assigned a stream
      stream_id = MediaStreamTrack.generate_stream_id()
      track1 = MediaStreamTrack.new(:audio)
      track2 = MediaStreamTrack.new(:audio, [stream_id])

      {:ok, _sender} = PeerConnection.add_track(pc1, track1)
      {:ok, _sender} = PeerConnection.add_track(pc1, track2)

      negotiate(pc1, pc2)

      assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{streams: []}}}
      assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{streams: [^stream_id]}}}
    end
  end

  describe "replace_track/3" do
    test "correct sender id" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      track1 = MediaStreamTrack.new(:audio)
      track2 = MediaStreamTrack.new(:audio)

      {:ok, sender} = PeerConnection.add_track(pc1, track1)
      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}
      :ok = negotiate(pc1, pc2)

      assert :ok == PeerConnection.replace_track(pc1, sender.id, track2)
      refute_receive {:ex_webrtc, ^pc1, :negotiation_needed}
    end

    test "invalid sender id" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, sender} = PeerConnection.add_track(pc, MediaStreamTrack.new(:audio))
      assert {:error, :invalid_sender_id} = PeerConnection.replace_track(pc, sender.id + 1, nil)
    end

    test "invalid transceiver direction" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc, :audio, direction: :recvonly)

      assert {:error, :invalid_transceiver_direction} =
               PeerConnection.replace_track(pc, tr.sender.id, nil)
    end

    test "invalid track type" do
      {:ok, pc} = PeerConnection.start_link()
      track1 = MediaStreamTrack.new(:audio)
      track2 = MediaStreamTrack.new(:video)
      {:ok, sender} = PeerConnection.add_track(pc, track1)
      assert {:error, :invalid_track_type} == PeerConnection.replace_track(pc, sender.id, track2)
    end
  end

  describe "remove_track/2" do
    test "correct sender id" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      track = MediaStreamTrack.new(:audio)
      {:ok, sender} = PeerConnection.add_track(pc1, track)
      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}

      :ok = negotiate(pc1, pc2)

      assert_receive {:ex_webrtc, ^pc2, {:track, pc2_track}}

      assert :ok = PeerConnection.remove_track(pc1, sender.id)
      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}

      :ok = negotiate(pc1, pc2)

      assert_receive {:ex_webrtc, ^pc2, {:track_muted, track_id}}
      assert track_id == pc2_track.id

      assert [tr1] = PeerConnection.get_transceivers(pc1)
      assert tr1.direction == :recvonly
      assert tr1.current_direction == :inactive
      assert tr1.sender.track == nil

      assert [tr2] = PeerConnection.get_transceivers(pc2)
      assert tr2.direction == :recvonly
      assert tr2.current_direction == :inactive
      assert tr2.receiver.track != nil
    end

    test "invalid sender id" do
      {:ok, pc} = PeerConnection.start_link()
      {:ok, sender} = PeerConnection.add_track(pc, MediaStreamTrack.new(:audio))
      assert {:error, :invalid_sender_id} == PeerConnection.remove_track(pc, sender.id + 1)
    end

    test "sender without track" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      {:ok, tr} = PeerConnection.add_transceiver(pc1, :audio)
      assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}
      :ok = negotiate(pc1, pc2)
      assert :ok == PeerConnection.remove_track(pc1, tr.sender.id)
      refute_receive {:ex_webrtc, ^pc1, :negotiation_needed}
    end
  end

  test "get_stats/2" do
    {:ok, pc1} = PeerConnection.start_link()

    # check initial state
    assert %{
             peer_connection: %{
               id: :peer_connection,
               type: :peer_connection,
               timestamp: timestamp,
               signaling_state: :stable,
               negotiation_needed: false,
               connection_state: :new
             },
             local_certificate: %{
               id: :local_certificate,
               type: :certificate,
               timestamp: timestamp,
               fingerprint_algorithm: :sha_256
             },
             remote_certificate: %{
               id: :remote_certificate,
               type: :certificate,
               timestamp: timestamp,
               fingerprint: nil,
               fingerprint_algorithm: nil,
               base64_certificate: nil
             },
             transport: %{
               id: :transport,
               type: :transport,
               timestamp: timestamp,
               ice_state: :new,
               ice_gathering_state: :new,
               dtls_state: :new,
               bytes_sent: 0,
               bytes_received: 0,
               packets_sent: 0,
               packets_received: 0,
               selected_candidate_pair_changes: 0,
               unmatched_requests: 0
             }
           } = stats = PeerConnection.get_stats(pc1)

    assert is_binary(stats.local_certificate.fingerprint)
    assert is_binary(stats.local_certificate.base64_certificate)

    assert stats.transport.ice_role == :unknown
    assert is_binary(stats.transport.ice_local_ufrag)

    groups = Enum.group_by(Map.values(stats), & &1.type)

    assert Map.get(groups, :inbound_rtp) == nil
    assert Map.get(groups, :outbound_rtp) == nil
    assert Map.get(groups, :local_candidate) == nil
    assert Map.get(groups, :remote_candidate) == nil
    assert Map.get(groups, :candidate_pair) == nil

    # negotiate tracks
    {:ok, pc2} = PeerConnection.start_link()

    track1 = MediaStreamTrack.new(:audio)
    track2 = MediaStreamTrack.new(:audio)

    {:ok, _sender} = PeerConnection.add_track(pc1, track1)
    {:ok, _sender} = PeerConnection.add_track(pc2, track2)

    :ok = negotiate(pc1, pc2)
    test_send_data(pc1, pc2, track1, track2)

    stats1 = PeerConnection.get_stats(pc1)
    stats2 = PeerConnection.get_stats(pc2)

    assert %{
             peer_connection: %{
               signaling_state: :stable,
               negotiation_needed: false,
               connection_state: :connected
             },
             remote_certificate: %{
               fingerprint_algorithm: :sha_256
             },
             transport: %{
               ice_state: :connected,
               ice_gathering_state: :complete,
               dtls_state: :connected
             }
           } = stats1

    assert stats1.transport.bytes_sent > 0
    assert stats1.transport.bytes_received > 0
    assert stats1.transport.packets_sent > 0
    assert stats1.transport.packets_received > 0

    assert is_binary(stats1.remote_certificate.fingerprint)
    assert is_binary(stats1.remote_certificate.base64_certificate)

    groups = Enum.group_by(Map.values(stats1), & &1.type)

    assert length(Map.get(groups, :inbound_rtp, [])) == 1
    assert length(Map.get(groups, :outbound_rtp, [])) == 1
    assert Map.get(groups, :local_candidate, []) != []
    assert Map.get(groups, :remote_candidate, []) != []
    assert Map.get(groups, :candidate_pair, []) != []

    assert %{
             peer_connection: %{
               signaling_state: :stable,
               negotiation_needed: false,
               connection_state: :connected
             },
             remote_certificate: %{
               fingerprint_algorithm: :sha_256
             },
             transport: %{
               ice_state: :connected,
               ice_gathering_state: :complete,
               dtls_state: :connected
             }
           } = stats2

    assert stats2.transport.bytes_sent > 0
    assert stats2.transport.bytes_received > 0
    assert stats2.transport.packets_sent > 0
    assert stats2.transport.packets_received > 0

    assert is_binary(stats2.remote_certificate.fingerprint)
    assert is_binary(stats2.remote_certificate.base64_certificate)

    groups = Enum.group_by(Map.values(stats2), & &1.type)

    assert length(Map.get(groups, :inbound_rtp, [])) == 1
    assert length(Map.get(groups, :outbound_rtp, [])) == 1
    assert Map.get(groups, :local_candidate, []) != []
    assert Map.get(groups, :remote_candidate, []) != []
    assert Map.get(groups, :candidate_pair, []) != []
  end

  test "get_stats/1 reports remote_inbound_rtp once receiver reports arrive" do
    {:ok, pc1} = PeerConnection.start_link()
    {:ok, pc2} = PeerConnection.start_link()

    track1 = MediaStreamTrack.new(:audio)
    track2 = MediaStreamTrack.new(:audio)

    {:ok, _sender} = PeerConnection.add_track(pc1, track1)
    {:ok, _sender} = PeerConnection.add_track(pc2, track2)

    :ok = negotiate(pc1, pc2)
    test_send_data(pc1, pc2, track1, track2)

    remote = await_remote_inbound_rtp(pc1, 60)

    assert remote.ssrc != nil
    assert remote.local_id != nil
    assert remote.kind == :audio
    assert remote.mid != nil
    assert remote.packets_lost >= 0
    assert remote.fraction_lost >= 0.0
    assert is_float(remote.jitter)

    assert remote.round_trip_time_measurements >= 1
    assert is_float(remote.round_trip_time)
    # loopback, so the rtt must be small but a real measurement
    assert remote.round_trip_time >= 0.0
    assert remote.round_trip_time < 1.0
    assert remote.total_round_trip_time >= remote.round_trip_time
  end

  defp await_remote_inbound_rtp(_pc, 0), do: flunk("no remote_inbound_rtp stats arrived")

  defp await_remote_inbound_rtp(pc, retries) do
    stats =
      pc
      |> PeerConnection.get_stats()
      |> Map.values()
      |> Enum.filter(&(&1.type == :remote_inbound_rtp))

    case stats do
      [remote] when remote.round_trip_time_measurements > 0 ->
        remote

      _other ->
        Process.sleep(100)
        await_remote_inbound_rtp(pc, retries - 1)
    end
  end

  test "get_stats/1 does not crash when the DTLS transport is unresponsive" do
    {:ok, pc} = PeerConnection.start_link()

    :ok = :sys.suspend(:sys.get_state(pc).dtls_transport)

    stats = PeerConnection.get_stats(pc)

    assert %{fingerprint: nil, fingerprint_algorithm: nil, base64_certificate: nil} =
             stats.local_certificate

    assert Process.alive?(pc)
  end

  test "get_stats/1 does not crash when the ICE transport is unresponsive" do
    {:ok, pc} = PeerConnection.start_link()

    :ok = :sys.suspend(:sys.get_state(pc).ice_pid)

    stats = PeerConnection.get_stats(pc)

    assert %{ice_state: :new, ice_role: :unknown, ice_local_ufrag: nil} = stats.transport
    assert Process.alive?(pc)
  end

  describe "close/1" do
    test "caller" do
      # test how does the side that calls close/1 behave
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      track = MediaStreamTrack.new(:audio)
      {:ok, _sender} = PeerConnection.add_track(pc1, track)
      {:ok, data_channel} = PeerConnection.create_data_channel(pc1, "label")
      :ok = negotiate(pc1, pc2)
      :ok = connect(pc1, pc2)

      # wait for data channel to be open
      assert_receive {:ex_webrtc, ^pc1, {:data_channel_state_change, _dc_ref, :open}}

      assert :ok = PeerConnection.close(pc1)
      assert true = Process.alive?(pc1)

      # Calling close/1 shouldn't result in emitting following events.
      # See https://www.w3.org/TR/webrtc/#dom-rtcpeerconnection-close
      refute_received {:ex_webrtc, ^pc1, {:signaling_state_change, :closed}}
      refute_received {:ex_webrtc, ^pc1, {:ice_connection_state_change, :closed}}
      refute_received {:ex_webrtc, ^pc1, {:dtls_transport_state_change, :closed}}
      refute_received {:ex_webrtc, ^pc1, {:connection_state_change, :closed}}

      # Transceivers and data channels should be stopped/closed
      [%{stopped: true}] = PeerConnection.get_transceivers(pc1)
      %{ready_state: :closed} = PeerConnection.get_data_channel(pc1, data_channel.ref)

      # Try to send RTP, it should be ignored
      packet = ExRTP.Packet.new(<<1, 2, 3>>)
      :ok = PeerConnection.send_rtp(pc1, track.id, packet)
      refute_receive {:ex_webrtc, ^pc2, {:rtp, _track_id, nil, _packet}}

      # Try to send data, it should be ignored
      :ok = PeerConnection.send_data(pc1, data_channel.ref, <<1, 2, 3>>)
      refute_receive {:ex_webrtc, ^pc2, {:data, _dc_ref, _data}}

      # Try to send RTCP, it should be ignored
      :ok = PeerConnection.send_pli(pc1, track.id)
      refute_receive {:ex_webrtc, ^pc2, {:rtcp, _}}
    end

    test "receiver" do
      # test how does the side that receives close_notify alert behave
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      track = MediaStreamTrack.new(:audio)
      {:ok, _sender} = PeerConnection.add_track(pc1, track)
      {:ok, data_channel} = PeerConnection.create_data_channel(pc1, "label")
      :ok = negotiate(pc1, pc2)
      :ok = connect(pc1, pc2)

      # wait for data channel to be open
      assert_receive {:ex_webrtc, ^pc1, {:data_channel_state_change, _dc_ref, :open}}

      assert :ok = PeerConnection.close(pc2)

      # only dtls transport should move to the closed state
      # this way peer connection can do ice restart with a different peer
      assert_receive {:ex_webrtc, ^pc1, {:dtls_transport_state_change, :closed}}
      refute_receive {:ex_webrtc, ^pc1, {:signaling_state_change, :closed}}
      refute_receive {:ex_webrtc, ^pc1, {:ice_connection_state_change, :closed}}
      refute_receive {:ex_webrtc, ^pc1, {:connection_state_change, :closed}}

      # the process should still be alive
      assert true = Process.alive?(pc1)

      [%{stopped: false}] = PeerConnection.get_transceivers(pc1)
      %{ready_state: :open} = PeerConnection.get_data_channel(pc1, data_channel.ref)

      # try to do ice-restart with a different peer
      flush_mailbox(pc1)

      {:ok, pc3} = PeerConnection.start_link()

      assert :ok = negotiate(pc1, pc3, ice_restart: true)
      assert :ok = connect(pc1, pc3)

      assert_received {:ex_webrtc, ^pc1, {:connection_state_change, :connecting}}

      :ok = PeerConnection.send_rtp(pc1, track.id, ExRTP.Packet.new(<<1, 2, 3>>))
      assert_receive {:ex_webrtc, ^pc3, {:rtp, _track_id, nil, _packet}}
    end
  end

  test "stop/1" do
    {:ok, pc} = PeerConnection.start()
    {:links, links} = Process.info(pc, :links)
    assert :ok == PeerConnection.stop(pc)
    assert false == Process.alive?(pc)
    assert_linked_dead(links)

    {:ok, pc} = PeerConnection.start()
    {:links, links} = Process.info(pc, :links)
    assert true == Process.exit(pc, :shutdown)
    assert false == Process.alive?(pc)
    assert_linked_dead(links)
  end

  # MISC TESTS

  describe "RTCP" do
    test "sends and handles PLI" do
      # turn off features in order to not receive unwanted RTCP packets
      {:ok, pc1} = PeerConnection.start_link(features: [])
      {:ok, pc2} = PeerConnection.start_link(features: [])

      %MediaStreamTrack{id: id1} = track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(pc1, track)

      :ok = negotiate(pc1, pc2)
      :ok = connect(pc1, pc2)

      assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{kind: :video, id: id2}}}

      # we have to send something on the track, otherwise pc2 won't know the ssrc of its track
      :ok = PeerConnection.send_rtp(pc1, track.id, ExRTP.Packet.new(<<3, 2, 5>>))
      assert_receive {:ex_webrtc, ^pc2, {:rtp, ^id2, _rid, _packet}}

      assert :ok = PeerConnection.send_pli(pc2, id2)

      assert_receive {:ex_webrtc, ^pc1, {:rtcp, [{^id1, pli}]}}
      assert %ExRTCP.Packet.PayloadFeedback.PLI{} = pli
    end

    test "sends NACK" do
      # turn off features in order to not receive unwanted RTCP packets
      {:ok, pc1} =
        PeerConnection.start_link(features: [:inbound_rtx, :outbound_rtx], rtcp_feedbacks: [])

      {:ok, pc2} =
        PeerConnection.start_link(features: [:inbound_rtx, :outbound_rtx], rtcp_feedbacks: [])

      %MediaStreamTrack{id: id1} = track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(pc1, track)

      :ok = negotiate(pc1, pc2)
      :ok = connect(pc1, pc2)

      assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{kind: :video, id: id2}}}

      # we have to send something on the track, otherwise pc2 won't know the ssrc of its track
      :ok =
        PeerConnection.send_rtp(
          pc1,
          track.id,
          ExRTP.Packet.new(<<3, 2, 5>>, sequence_number: 100)
        )

      assert_receive {:ex_webrtc, ^pc2, {:rtp, ^id2, _rid, _packet}}

      :ok =
        PeerConnection.send_rtp(
          pc1,
          track.id,
          ExRTP.Packet.new(<<3, 2, 5>>, sequence_number: 102)
        )

      assert_receive {:ex_webrtc, ^pc2, {:rtp, ^id2, _rid, _packet}}

      assert_receive {:ex_webrtc, ^pc1, {:rtcp, [{^id1, nack}]}}
      assert %ExRTCP.Packet.TransportFeedback.NACK{nacks: [%{pid: 101}]} = nack
    end
  end

  describe "send data in both directions on a single transceiver" do
    test "using one negotiation" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()

      track1 = MediaStreamTrack.new(:audio)
      track2 = MediaStreamTrack.new(:audio)

      {:ok, _sender} = PeerConnection.add_track(pc1, track1)
      {:ok, offer} = PeerConnection.create_offer(pc1)
      :ok = PeerConnection.set_local_description(pc1, offer)
      :ok = PeerConnection.set_remote_description(pc2, offer)

      [tr] = PeerConnection.get_transceivers(pc2)
      :ok = PeerConnection.set_transceiver_direction(pc2, tr.id, :sendrecv)
      :ok = PeerConnection.replace_track(pc2, tr.sender.id, track2)

      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)
      :ok = PeerConnection.set_remote_description(pc1, answer)

      test_send_data(pc1, pc2, track1, track2)
    end

    test "using one negotiation, with tracks added beforehand" do
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()

      track1 = MediaStreamTrack.new(:audio)
      track2 = MediaStreamTrack.new(:audio)

      {:ok, _sender} = PeerConnection.add_track(pc1, track1)
      {:ok, _sender} = PeerConnection.add_track(pc2, track2)

      :ok = negotiate(pc1, pc2)

      test_send_data(pc1, pc2, track1, track2)
    end

    test "using renegotiation" do
      # setup track pc1 -> pc2
      {:ok, pc1} = PeerConnection.start_link()
      {:ok, pc2} = PeerConnection.start_link()
      track1 = MediaStreamTrack.new(:audio)
      {:ok, _sender} = PeerConnection.add_track(pc1, track1)
      :ok = negotiate(pc1, pc2)
      # setup track pc2 -> pc1
      track2 = MediaStreamTrack.new(:audio)
      {:ok, _sender} = PeerConnection.add_track(pc2, track2)

      :ok = negotiate(pc2, pc1)

      test_send_data(pc1, pc2, track1, track2)
    end

    test "using simulcast" do
      {:ok, pc} = PeerConnection.start_link()
      track = MediaStreamTrack.new(:video)
      {:ok, _sender} = PeerConnection.add_track(pc, track)
      {:ok, offer} = PeerConnection.create_offer(pc)

      # ExWebRTC does not support outbound Simulcast
      # so this needs to be a little hacky
      rids = ["h", "l", "m"]
      %ExSDP{} = sdp = ExSDP.parse!(offer.sdp)
      [video] = sdp.media

      video =
        Enum.reduce(rids, video, fn rid, video ->
          attr = %ExSDP.Attribute.RID{id: rid, direction: :send}
          ExSDP.add_attribute(video, attr)
        end)

      video = ExSDP.add_attribute(video, %ExSDP.Attribute.Simulcast{send: rids})
      sdp = %{sdp | media: [video]}
      offer = %ExWebRTC.SessionDescription{sdp: to_string(sdp), type: :offer}

      {:ok, pc2} = PeerConnection.start_link()
      :ok = PeerConnection.set_remote_description(pc2, offer)
      {:ok, answer} = PeerConnection.create_answer(pc2)
      :ok = PeerConnection.set_local_description(pc2, answer)
      [transceiver] = PeerConnection.get_transceivers(pc2)

      assert %ExSDP.Attribute.Extmap{id: rid_id} =
               Enum.find(transceiver.header_extensions, &(&1.uri == @rid_uri))

      assert %ExSDP.Attribute.Extmap{id: mid_id} =
               Enum.find(transceiver.header_extensions, &(&1.uri == @mid_uri))

      assert %ExSDP.Attribute.Extmap{id: twcc_id} =
               Enum.find(transceiver.header_extensions, &(&1.uri == @twcc_uri))

      assert_receive {:ex_webrtc, ^pc2,
                      {:track, %MediaStreamTrack{kind: :video, id: id2, rids: ^rids}}}

      rids
      |> Enum.with_index()
      |> Enum.each(fn {rid, idx} ->
        rid_ext = %ExRTP.Packet.Extension{data: rid, id: rid_id}
        mid_ext = %ExRTP.Packet.Extension{data: transceiver.mid, id: mid_id}
        twcc_ext = %ExRTP.Packet.Extension{data: <<idx::16>>, id: twcc_id}
        payload = <<idx, idx, idx>>

        ExRTP.Packet.new(payload,
          payload_type: transceiver.receiver.codec.payload_type,
          sequence_number: 100_000 * idx,
          timestamp: 100_000 * idx,
          ssrc: 100 * idx
        )
        |> ExRTP.Packet.add_extension(rid_ext)
        |> ExRTP.Packet.add_extension(mid_ext)
        |> ExRTP.Packet.add_extension(twcc_ext)
        |> ExRTP.Packet.encode()
        |> then(&send(pc2, {:dtls_transport, :fake_pid, {:rtp, &1}}))

        assert_receive {:ex_webrtc, ^pc2, {:rtp, ^id2, ^rid, %ExRTP.Packet{payload: ^payload}}}
      end)
    end
  end

  defp test_send_data(pc1, pc2, track1, track2) do
    assert :ok = connect(pc1, pc2)

    # receive track info
    assert_receive {:ex_webrtc, ^pc1, {:track, %MediaStreamTrack{kind: :audio, id: id1}}}
    assert_receive {:ex_webrtc, ^pc2, {:track, %MediaStreamTrack{kind: :audio, id: id2}}}

    # check transceivers
    assert [tr1] = PeerConnection.get_transceivers(pc1)
    assert [tr2] = PeerConnection.get_transceivers(pc1)

    assert tr1.mid == tr2.mid
    assert tr1.current_direction == :sendrecv
    assert tr2.current_direction == :sendrecv

    # send data
    payload = <<3, 2, 5>>
    packet = ExRTP.Packet.new(payload)
    :ok = PeerConnection.send_rtp(pc1, track1.id, packet)

    assert_receive {:ex_webrtc, ^pc2, {:rtp, ^id2, nil, %ExRTP.Packet{payload: ^payload}}}

    payload = <<7, 8, 9>>
    packet = ExRTP.Packet.new(payload)
    :ok = PeerConnection.send_rtp(pc2, track2.id, packet)

    assert_receive {:ex_webrtc, ^pc1, {:rtp, ^id1, nil, %ExRTP.Packet{payload: ^payload}}}
  end

  test "updates rtp header extension ids and payload types" do
    # check whether we update our RTP header extension ids
    # and payload types when we receive a remote offer with different ones
    {:ok, pc1} = PeerConnection.start_link()
    {:ok, _} = PeerConnection.add_transceiver(pc1, :audio)
    {:ok, offer} = PeerConnection.create_offer(pc1)

    sdp = ExSDP.parse!(offer.sdp)

    # munge Extmap and RTPMappingsso so that we use different ids and pts
    [mline] = sdp.media

    extmaps =
      mline
      |> ExSDP.get_attributes(:extmap)
      |> Enum.map(fn extmap -> %{extmap | id: extmap.id + 1} end)

    rtp_mappings =
      mline
      |> ExSDP.get_attributes(:rtpmap)
      |> Enum.map(fn rtp_mapping ->
        %{rtp_mapping | payload_type: rtp_mapping.payload_type + 1}
      end)

    fmtps =
      mline
      |> ExSDP.get_attributes(:fmtp)
      |> Enum.map(fn fmtp -> %{fmtp | pt: fmtp.pt + 1} end)

    mline =
      mline
      |> ExSDP.delete_attributes([:extmap, :rtpmap, :fmtp])
      |> ExSDP.add_attributes(extmaps ++ rtp_mappings ++ fmtps)

    sdp = %{sdp | media: [mline]}

    offer = %SessionDescription{type: :offer, sdp: to_string(sdp)}

    {:ok, pc2} = PeerConnection.start_link()
    :ok = PeerConnection.set_remote_description(pc2, offer)
    {:ok, answer} = PeerConnection.create_answer(pc2)
    :ok = PeerConnection.set_local_description(pc2, answer)

    {:ok, _} = PeerConnection.add_transceiver(pc2, :audio)
    {:ok, offer} = PeerConnection.create_offer(pc2)

    [audio1, audio2] = ExSDP.parse!(offer.sdp).media

    assert ExSDP.get_attributes(audio1, :extmap) ==
             ExSDP.get_attributes(audio2, :extmap)

    assert ExSDP.get_attributes(audio1, :rtpmap) ==
             ExSDP.get_attributes(audio2, :rtpmap)

    assert ExSDP.get_attributes(audio1, :fmtp) == ExSDP.get_attributes(audio2, :fmtp)

    :ok = PeerConnection.stop(pc1)
    :ok = PeerConnection.stop(pc2)
  end

  test "reject incoming track" do
    {:ok, pc1} = PeerConnection.start_link()
    {:ok, pc2} = PeerConnection.start_link()
    {:ok, _tr} = PeerConnection.add_transceiver(pc1, :audio)
    {:ok, offer} = PeerConnection.create_offer(pc1)
    :ok = PeerConnection.set_local_description(pc1, offer)

    :ok = PeerConnection.set_remote_description(pc2, offer)
    assert_receive {:ex_webrtc, ^pc2, {:track, track}}
    [tr] = PeerConnection.get_transceivers(pc2)
    :ok = PeerConnection.set_transceiver_direction(pc2, tr.id, :inactive)
    {:ok, answer} = PeerConnection.create_answer(pc2)
    :ok = PeerConnection.set_local_description(pc2, answer)

    :ok = PeerConnection.set_remote_description(pc1, answer)

    assert_receive {:ex_webrtc, ^pc2, {:track_muted, track_id}}
    assert track.id == track_id

    assert [%RTPTransceiver{direction: :sendrecv, current_direction: :inactive}] =
             PeerConnection.get_transceivers(pc1)

    assert [%RTPTransceiver{direction: :inactive, current_direction: :inactive}] =
             PeerConnection.get_transceivers(pc2)
  end

  test "no supported codecs" do
    {:ok, pc1} =
      PeerConnection.start_link(
        video_codecs: [
          %RTPCodecParameters{
            payload_type: 96,
            mime_type: "video/VP8",
            clock_rate: 90_000
          }
        ]
      )

    {:ok, pc2} =
      PeerConnection.start_link(
        video_codecs: [
          %RTPCodecParameters{
            payload_type: 45,
            mime_type: "video/AV1",
            clock_rate: 90_000
          }
        ]
      )

    {:ok, _tr} = PeerConnection.add_transceiver(pc1, :video)

    assert_receive {:ex_webrtc, ^pc1, :negotiation_needed}

    :ok = negotiate(pc1, pc2)

    assert [] == PeerConnection.get_transceivers(pc1)
    assert [] == PeerConnection.get_transceivers(pc2)

    assert_receive {:ex_webrtc, ^pc1, {:track_ended, _track_id}}
    assert_receive {:ex_webrtc, ^pc2, {:track, pc2_track}}
    pc2_track_id = pc2_track.id
    assert_receive {:ex_webrtc, ^pc2, {:track_muted, ^pc2_track_id}}
    assert_receive {:ex_webrtc, ^pc2, {:track_ended, ^pc2_track_id}}

    # make sure there was only one negotiation_needed fired
    refute_receive {:ex_webrtc, ^pc1, :negotiation_needed}
    refute_receive {:ex_webrtc, ^pc2, :negotiation_needed}, 0
  end

  test "rejects mlines of unsupported media types" do
    {:ok, pc} = PeerConnection.start_link()

    text_mline =
      ExSDP.Media.new("text", 9, "UDP/TLS/RTP/SAVPF", [98])
      |> ExSDP.add_attributes([:rtcp_mux, :sendrecv])
      |> ExSDP.add_attributes(
        setup: :active,
        mid: "0",
        ice_ufrag: "someufrag",
        ice_pwd: "somepwd",
        fingerprint: {:sha256, @fingerprint}
      )
      |> ExSDP.add_attribute(%ExSDP.Attribute.RTPMapping{
        payload_type: 98,
        encoding: "t140",
        clock_rate: 1000
      })

    audio_mline =
      @audio_mline
      |> ExSDP.delete_attribute(:mid)
      |> ExSDP.add_attribute({:mid, "1"})
      |> ExSDP.add_attribute(%ExSDP.Attribute.RTPMapping{
        payload_type: 108,
        encoding: "opus",
        clock_rate: 48_000,
        params: 2
      })

    sdp =
      ExSDP.new()
      |> ExSDP.add_attribute(%ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [0, 1]})
      |> ExSDP.add_media([text_mline, audio_mline])
      |> to_string()

    offer = %SessionDescription{type: :offer, sdp: sdp}
    :ok = PeerConnection.set_remote_description(pc, offer)

    # RTP sent on the unsupported mline is dropped
    packet = ExRTP.Packet.new(<<0>>, payload_type: 98) |> ExRTP.Packet.encode()
    send(pc, {:dtls_transport, self(), {:rtp, packet}})

    {:ok, answer} = PeerConnection.create_answer(pc)
    :ok = PeerConnection.set_local_description(pc, answer)

    assert [%ExSDP.Media{type: :text, port: 0}, %ExSDP.Media{type: :audio, port: 9}] =
             ExSDP.parse!(answer.sdp).media

    assert [%RTPTransceiver{kind: :audio, mid: "1"}] = PeerConnection.get_transceivers(pc)

    assert_receive {:ex_webrtc, ^pc, {:track, %MediaStreamTrack{kind: :audio}}}
    refute_receive {:ex_webrtc, ^pc, {:track, _track}}, 0

    # the rejected mline has to stay in place in subsequent offers
    {:ok, offer} = PeerConnection.create_offer(pc)
    :ok = PeerConnection.set_local_description(pc, offer)

    assert [%ExSDP.Media{type: :text, port: 0}, %ExSDP.Media{type: :audio, port: 9}] =
             ExSDP.parse!(offer.sdp).media
  end

  test "rejects non-RTP mlines that don't have rtcp-mux" do
    {:ok, pc} = PeerConnection.start_link()

    bfcp_mline =
      %ExSDP.Media{@audio_mline | type: :application, protocol: "UDP/TLS/BFCP", fmt: "*"}
      |> ExSDP.delete_attributes([:rtcp_mux, :sendrecv])

    offer = build_offer([bfcp_mline, opus_mline()])
    :ok = PeerConnection.set_remote_description(pc, offer)
    {:ok, answer} = PeerConnection.create_answer(pc)
    :ok = PeerConnection.set_local_description(pc, answer)

    assert [%ExSDP.Media{type: :application, port: 0}, %ExSDP.Media{type: :audio, port: 9}] =
             ExSDP.parse!(answer.sdp).media
  end

  test "keeps mline indices when a data channel and an unsupported mline come first" do
    {:ok, pc} = PeerConnection.start_link()

    data_mline =
      %ExSDP.Media{
        @audio_mline
        | type: :application,
          protocol: "UDP/DTLS/SCTP",
          fmt: "webrtc-datachannel"
      }
      |> ExSDP.delete_attributes([:rtcp_mux, :sendrecv])
      |> ExSDP.add_attribute({"sctp-port", "5000"})

    text_mline = %ExSDP.Media{@audio_mline | type: :text, fmt: [98]}

    offer = build_offer([data_mline, text_mline, opus_mline()])
    :ok = PeerConnection.set_remote_description(pc, offer)
    {:ok, answer} = PeerConnection.create_answer(pc)
    :ok = PeerConnection.set_local_description(pc, answer)

    {:ok, offer} = PeerConnection.create_offer(pc)

    assert [
             %ExSDP.Media{type: :application, port: 9},
             %ExSDP.Media{type: :text, port: 0},
             %ExSDP.Media{type: :audio, port: 9}
           ] = ExSDP.parse!(offer.sdp).media

    :ok = PeerConnection.set_local_description(pc, offer)
  end

  test "stops the transceiver when renegotiation changes its mline to an unsupported type" do
    {:ok, pc} = PeerConnection.start_link()

    answer = fn type, mid, codec ->
      mline =
        %ExSDP.Media{@audio_mline | type: type, fmt: [codec.payload_type]}
        |> ExSDP.delete_attribute(:mid)
        |> ExSDP.add_attribute({:mid, mid})
        |> ExSDP.add_attribute(codec)

      sdp =
        ExSDP.new()
        |> ExSDP.add_attribute(%ExSDP.Attribute.Group{semantics: "BUNDLE", mids: [mid]})
        |> ExSDP.add_media(mline)
        |> to_string()

      :ok = PeerConnection.set_remote_description(pc, %SessionDescription{type: :offer, sdp: sdp})
      {:ok, answer} = PeerConnection.create_answer(pc)
      :ok = PeerConnection.set_local_description(pc, answer)
      ExSDP.parse!(answer.sdp).media
    end

    opus = %ExSDP.Attribute.RTPMapping{
      payload_type: 108,
      encoding: "opus",
      clock_rate: 48_000,
      params: 2
    }

    t140 = %ExSDP.Attribute.RTPMapping{payload_type: 98, encoding: "t140", clock_rate: 1000}
    vp8 = %ExSDP.Attribute.RTPMapping{payload_type: 96, encoding: "VP8", clock_rate: 90_000}

    assert [%ExSDP.Media{port: 9}] = answer.("audio", "0", opus)
    assert_receive {:ex_webrtc, ^pc, {:track, %MediaStreamTrack{kind: :audio, id: track_id}}}

    assert [%ExSDP.Media{type: :text, port: 0}] = answer.("text", "0", t140)
    assert_receive {:ex_webrtc, ^pc, {:track_muted, ^track_id}}
    assert_receive {:ex_webrtc, ^pc, {:track_ended, ^track_id}}
    assert [] = PeerConnection.get_transceivers(pc)

    # The remote peer can reuse the rejected slot with a new mid.
    assert [%ExSDP.Media{type: :video, port: 9}] = answer.("video", "2", vp8)
    assert [%RTPTransceiver{kind: :video, mid: "2"}] = PeerConnection.get_transceivers(pc)
    assert_receive {:ex_webrtc, ^pc, {:track, %MediaStreamTrack{kind: :video}}}
  end

  defp opus_mline() do
    ExSDP.add_attribute(@audio_mline, %ExSDP.Attribute.RTPMapping{
      payload_type: 108,
      encoding: "opus",
      clock_rate: 48_000,
      params: 2
    })
  end

  # Uses the position of each mline as its mid.
  defp build_offer(mlines) do
    mlines =
      mlines
      |> Enum.with_index()
      |> Enum.map(fn {mline, idx} ->
        mline |> ExSDP.delete_attribute(:mid) |> ExSDP.add_attribute({:mid, "#{idx}"})
      end)

    mids = Enum.to_list(0..(length(mlines) - 1))

    sdp =
      ExSDP.new()
      |> ExSDP.add_attribute(%ExSDP.Attribute.Group{semantics: "BUNDLE", mids: mids})
      |> ExSDP.add_media(mlines)
      |> to_string()

    %SessionDescription{type: :offer, sdp: sdp}
  end

  defp assert_linked_dead(links) do
    Enum.each(links, fn link ->
      if Process.info(link)[:registered_name] != ExWebRTC.Registry.PIDPartition0 do
        ref = Process.monitor(link)
        assert_receive {:DOWN, ^ref, :process, ^link, _}, 2000
      end
    end)
  end

  defp flush_mailbox(pid) do
    receive do
      {:ex_webrtc, ^pid, _msg} -> flush_mailbox(pid)
    after
      0 -> :ok
    end
  end
end
