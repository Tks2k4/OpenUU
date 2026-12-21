use std::fs;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use openuu_core::identity::DeviceIdentity;
use openuu_core::protocol::pb;
use openuu_core::transport::{
    accept_client_session_guarded, accept_iroh_session, bind_host_endpoint, connect_to_host,
    connect_via_iroh, register_download_destination, HostToolPolicy, IncomingChannels, PeerSession,
};
use openuu_core::wan::PinRateLimiter;

fn temp_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "openuu_e2e_{}_{}",
        tag,
        uuid::Uuid::new_v4()
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

async fn wait_for_fs_resp(
    rx: &mut tokio::sync::mpsc::Receiver<pb::ControlEnvelope>,
    req_id: u64,
) -> pb::FsResponse {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Some(env)) = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await {
            if let Some(pb::control_envelope::Payload::FsResp(resp)) = env.payload {
                if resp.req_id == req_id {
                    return resp;
                }
            }
        }
    }
    panic!("timed out waiting for FsResponse req_id={req_id}");
}

async fn wait_for_transfer_completed(
    rx: &mut tokio::sync::mpsc::Receiver<pb::ControlEnvelope>,
    transfer_id: &str,
) -> pb::FileTransferProgress {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Some(env)) = tokio::time::timeout(Duration::from_secs(2), rx.recv()).await {
            if let Some(pb::control_envelope::Payload::FileTransferProgress(fp)) = env.payload {
                if fp.transfer_id == transfer_id && (fp.state == 0 || fp.state == 3 || fp.state == 4)
                {
                    return fp;
                }
            }
        }
    }
    panic!("timed out waiting for FileTransferProgress completed for {transfer_id}");
}

async fn exercise_files_and_terminal(
    client_session: Arc<PeerSession>,
    client_channels: &mut IncomingChannels,
    host_root: &PathBuf,
    client_work: &PathBuf,
) {
    // 1. GetRoots
    client_session
        .send_control(&pb::ControlEnvelope {
            seq: 1,
            payload: Some(pb::control_envelope::Payload::FsReq(pb::FsRequest {
                req_id: 101,
                op: Some(pb::fs_request::Op::GetRoots(pb::FsGetRootsReq {})),
            })),
        })
        .await
        .unwrap();
    let roots_resp = wait_for_fs_resp(&mut client_channels.control_rx, 101).await;
    assert!(roots_resp.ok, "get_roots failed: {}", roots_resp.error);

    // 2. Mkdir
    let sub_dir = host_root.join("e2e_sub");
    client_session
        .send_control(&pb::ControlEnvelope {
            seq: 2,
            payload: Some(pb::control_envelope::Payload::FsReq(pb::FsRequest {
                req_id: 102,
                op: Some(pb::fs_request::Op::Mkdir(pb::FsMkdirReq {
                    path: sub_dir.to_string_lossy().to_string(),
                })),
            })),
        })
        .await
        .unwrap();
    let mkdir_resp = wait_for_fs_resp(&mut client_channels.control_rx, 102).await;
    assert!(mkdir_resp.ok, "mkdir failed: {}", mkdir_resp.error);
    assert!(sub_dir.is_dir());

    // 3. Upload 256 KiB binary file Client -> Host
    let payload: Vec<u8> = (0..(256 * 1024)).map(|i| ((i * 31 + 7) % 251) as u8).collect();
    let src_local = client_work.join("upload_sample.bin");
    fs::write(&src_local, &payload).unwrap();
    let remote_dest = sub_dir.join("uploaded.bin");

    client_session
        .send_file_transfer_upload(
            "tx-up-1".into(),
            src_local,
            remote_dest.to_string_lossy().to_string(),
            0,
        )
        .await
        .unwrap();
    let up_prog = wait_for_transfer_completed(&mut client_channels.control_rx, "tx-up-1").await;
    assert_eq!(up_prog.state, 0, "upload failed: {}", up_prog.error);
    assert_eq!(fs::read(&remote_dest).unwrap(), payload);

    // 4. Preview file
    client_session
        .send_control(&pb::ControlEnvelope {
            seq: 3,
            payload: Some(pb::control_envelope::Payload::FsReq(pb::FsRequest {
                req_id: 103,
                op: Some(pb::fs_request::Op::Preview(pb::FsPreviewReq {
                    path: remote_dest.to_string_lossy().to_string(),
                    max_bytes: 128,
                })),
            })),
        })
        .await
        .unwrap();
    let prev_resp = wait_for_fs_resp(&mut client_channels.control_rx, 103).await;
    assert!(prev_resp.ok);
    let Some(pb::fs_response::Result::Preview(prev)) = prev_resp.result else {
        panic!("expected preview");
    };
    assert_eq!(prev.data.len(), 128);
    assert!(prev.truncated);
    assert_eq!(prev.data.as_slice(), &payload[..128]);

    // 5. Resumed Download Host -> Client: pre-seed first 64 KiB in `.openuu.part`, resume from offset 65536!
    let dl_dest = client_work.join("downloaded.bin");
    let dl_part = PathBuf::from(format!("{}.openuu.part", dl_dest.to_string_lossy()));
    fs::write(&dl_part, &payload[..65536]).unwrap();
    register_download_destination("tx-dl-1", dl_dest.clone());

    client_session
        .send_control(&pb::ControlEnvelope {
            seq: 4,
            payload: Some(pb::control_envelope::Payload::FsReq(pb::FsRequest {
                req_id: 104,
                op: Some(pb::fs_request::Op::Download(pb::FsDownloadReq {
                    transfer_id: "tx-dl-1".into(),
                    path: remote_dest.to_string_lossy().to_string(),
                    offset: 65536,
                    max_bytes: 0,
                })),
            })),
        })
        .await
        .unwrap();
    let dl_prog = wait_for_transfer_completed(&mut client_channels.control_rx, "tx-dl-1").await;
    assert_eq!(dl_prog.state, 0, "download failed: {}", dl_prog.error);
    assert_eq!(fs::read(&dl_dest).unwrap(), payload);

    // 6. Path traversal rejection
    client_session
        .send_control(&pb::ControlEnvelope {
            seq: 5,
            payload: Some(pb::control_envelope::Payload::FsReq(pb::FsRequest {
                req_id: 105,
                op: Some(pb::fs_request::Op::ListDir(pb::FsListDirReq {
                    path: host_root.join("..").to_string_lossy().to_string(),
                    show_hidden: true,
                })),
            })),
        })
        .await
        .unwrap();
    let esc_resp = wait_for_fs_resp(&mut client_channels.control_rx, 105).await;
    assert!(!esc_resp.ok, "path traversal should be rejected");

    // 7. Remote Terminal interactive execution + credit return + clean exit
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        client_session
            .send_control(&pb::ControlEnvelope {
                seq: 6,
                payload: Some(pb::control_envelope::Payload::TermOpen(pb::TermOpenRequest {
                    term_id: 42,
                    cols: 80,
                    rows: 24,
                    shell: "/bin/sh".into(),
                    cwd: host_root.to_string_lossy().to_string(),
                })),
            })
            .await
            .unwrap();

        let mut opened = false;
        let mut out_bytes = Vec::new();
        let mut saw_close = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
        while tokio::time::Instant::now() < deadline {
            if let Ok(Some(env)) =
                tokio::time::timeout(Duration::from_millis(500), client_channels.control_rx.recv())
                    .await
            {
                match env.payload {
                    Some(pb::control_envelope::Payload::TermOpenResp(r)) if r.term_id == 42 => {
                        assert!(r.ok, "term open failed: {}", r.error);
                        opened = true;
                        client_session
                            .send_control(&pb::ControlEnvelope {
                                seq: 7,
                                payload: Some(pb::control_envelope::Payload::TermData(
                                    pb::TermData {
                                        term_id: 42,
                                        data: b"echo E2E_TERM_MAGIC_999\nexit 0\n".to_vec(),
                                        seq: 1,
                                    },
                                )),
                            })
                            .await
                            .unwrap();
                    }
                    Some(pb::control_envelope::Payload::TermData(td)) if td.term_id == 42 => {
                        out_bytes.extend_from_slice(&td.data);
                        client_session
                            .send_control(&pb::ControlEnvelope {
                                seq: 8,
                                payload: Some(pb::control_envelope::Payload::TermCredit(
                                    pb::TermFlowCredit {
                                        term_id: 42,
                                        credit_bytes: td.data.len() as u32,
                                    },
                                )),
                            })
                            .await
                            .unwrap();
                    }
                    Some(pb::control_envelope::Payload::TermClose(tc)) if tc.term_id == 42 => {
                        saw_close = true;
                        break;
                    }
                    _ => {}
                }
            }
        }
        assert!(opened, "expected TermOpenResp");
        let text = String::from_utf8_lossy(&out_bytes);
        assert!(
            text.contains("E2E_TERM_MAGIC_999"),
            "expected terminal output marker, got: {text:?}"
        );
        assert!(saw_close, "expected TermClose");
    }
}

#[tokio::test]
async fn e2e_lan_quic_files_and_terminal_with_policy_enforcement() {
    let host_root = temp_dir("lan_host");
    let client_work = temp_dir("lan_client");

    let mut host_id = DeviceIdentity::ephemeral("Host-LAN").unwrap();
    // Defaults are now enabled for both files and terminal; explicitly disable terminal to test enforcement.
    assert!(host_id.allow_remote_files);
    assert!(host_id.allow_remote_terminal);
    host_id.allow_remote_terminal = false;
    host_id.remote_files_root = host_root.to_string_lossy().to_string();
    let client_id = DeviceIdentity::ephemeral("Client-LAN").unwrap();

    let bind_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0);
    let server_ep = bind_host_endpoint(&host_id, bind_addr).unwrap();
    let port = server_ep.local_addr().unwrap().port();
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
    let limiter = Arc::new(PinRateLimiter::default());

    let host_id_clone = host_id.clone();
    let limiter_clone = Arc::clone(&limiter);
    let host_task = tokio::spawn(async move {
        let (sess, _ch, _hello, _) = accept_client_session_guarded(
            &server_ep,
            &host_id_clone,
            Some("123456"),
            &limiter_clone,
        )
        .await
        .unwrap();
        sess
    });

    let (client_sess, mut client_ch, ack) =
        connect_to_host(&client_id, addr, "123456").await.unwrap();
    let host_sess = host_task.await.unwrap();

    assert!(ack.supports_files);
    assert!(ack.files_enabled);
    assert!(!ack.terminal_enabled);

    // Verify terminal is rejected while disabled
    client_sess
        .send_control(&pb::ControlEnvelope {
            seq: 1,
            payload: Some(pb::control_envelope::Payload::TermOpen(pb::TermOpenRequest {
                term_id: 1,
                cols: 80,
                rows: 24,
                shell: String::new(),
                cwd: String::new(),
            })),
        })
        .await
        .unwrap();
    let rejected = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            if let Some(env) = client_ch.control_rx.recv().await {
                if let Some(pb::control_envelope::Payload::TermOpenResp(r)) = env.payload {
                    return r;
                }
            }
        }
    })
    .await
    .unwrap();
    assert!(!rejected.ok);
    assert!(rejected.error.contains("disabled"));

    // Dynamically enable remote terminal on the live Host session!
    host_sess.set_host_tool_policy(HostToolPolicy {
        allow_files: true,
        allow_terminal: true,
        files_root: host_root.to_string_lossy().to_string(),
    });

    exercise_files_and_terminal(
        Arc::clone(&client_sess),
        &mut client_ch,
        &host_root,
        &client_work,
    )
    .await;

    client_sess.close();
    host_sess.close();
    let _ = fs::remove_dir_all(&host_root);
    let _ = fs::remove_dir_all(&client_work);
}

#[tokio::test]
async fn e2e_iroh_files_and_terminal() {
    let host_root = temp_dir("iroh_host");
    let client_work = temp_dir("iroh_client");

    let mut host_id = DeviceIdentity::ephemeral("Host-Iroh").unwrap();
    host_id.allow_remote_files = true;
    host_id.allow_remote_terminal = true;
    host_id.remote_files_root = host_root.to_string_lossy().to_string();
    let client_id = DeviceIdentity::ephemeral("Client-Iroh").unwrap();

    let host_ep = iroh::Endpoint::builder(iroh::endpoint::presets::N0)
        .secret_key(host_id.iroh_secret.clone())
        .alpns(vec![b"openuu/1".to_vec()])
        .relay_mode(iroh::RelayMode::Disabled)
        .bind()
        .await
        .unwrap();
    let client_ep = iroh::Endpoint::builder(iroh::endpoint::presets::N0)
        .secret_key(client_id.iroh_secret.clone())
        .relay_mode(iroh::RelayMode::Disabled)
        .bind()
        .await
        .unwrap();

    let host_addr = host_ep.addr();
    let limiter = Arc::new(PinRateLimiter::default());
    let host_id_clone = host_id.clone();
    let host_ep_clone = host_ep.clone();
    let limiter_clone = Arc::clone(&limiter);
    let host_task = tokio::spawn(async move {
        let (sess, _ch, _hello, _) =
            accept_iroh_session(&host_ep_clone, &host_id_clone, Some("654321"), &limiter_clone)
                .await
                .unwrap();
        sess
    });

    let (client_sess, mut client_ch, ack, _pk) =
        connect_via_iroh(&client_ep, &client_id, host_addr, "654321")
            .await
            .unwrap();
    let host_sess = host_task.await.unwrap();

    assert!(ack.supports_files);
    assert!(ack.files_enabled);
    assert!(ack.terminal_enabled);

    exercise_files_and_terminal(
        Arc::clone(&client_sess),
        &mut client_ch,
        &host_root,
        &client_work,
    )
    .await;

    client_sess.close();
    host_sess.close();
    host_ep.close().await;
    client_ep.close().await;
    let _ = fs::remove_dir_all(&host_root);
    let _ = fs::remove_dir_all(&client_work);
}
