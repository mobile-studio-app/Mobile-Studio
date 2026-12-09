//! Launch with JIT: starts another app on the phone under the phone's own debugger, so it can
//! compile code at run time (Java, emulators).
//!
//! Over Keep Installed's tunnel (see lease.rs): the Developer Disk Image is installed if it isn't
//! (iOS 26.4 and later take it as a cryptex, personalised by Apple for this phone), the app is
//! launched suspended (DVT process control), and debugserver (debugproxy) attaches to it.
//!
//! - Before iOS 26, attaching is enough: the app is marked as debugged, which allows JIT, and
//!   the debugger detaches straight away.
//! - From iOS 26 (TXM), memory for compiled code has to be prepared by the debugger itself. The
//!   app stops at `brk` instructions to ask for it, and the debugger stays attached and answers
//!   until the app says it's done. The requests, as apps written for it make them (Amethyst,
//!   emulators): `brk #0xf00d` with the command in x16 (0 detach, 1 prepare a region of x1
//!   bytes at x0, allocating it when x0 is 0, with the address returned in x0; 2 a script for the
//!   debugger at x0 (x1 bytes); 3 detach after the first legacy request when x0 isn't 0; 4 make
//!   x1 bytes at x0 patchable), `brk #0x68` (a script), and the older `brk #0x69` (a region of
//!   x0 bytes). This handles them natively; scripts aren't run, but sending one says the app
//!   speaks the newer requests (Amethyst's extension: 0x69 then prepares a region).
//!
//! A heartbeat keeps the phone's side of the tunnel alive while it waits, which can be minutes
//! (Amethyst asks when the game starts, not when the launcher opens).

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use serde_json::{json, Value};

use idevice::debug_proxy::{DebugProxyClient, DebugserverCommand};
use idevice::dvt::process_control::ProcessControlClient;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::heartbeat::HeartbeatClient;
use idevice::{ReadWrite, RsdService};

use crate::lease::{required, tunnel, Asker};

const PAGE: u64 = 0x4000;

/// The debugger's connection, with GDB remote protocol helpers.
struct Debugger {
    proxy: DebugProxyClient<Box<dyn ReadWrite>>,
}

/// Where the app stopped.
struct Stop {
    signal: u8,
    thread: String,
    registers: std::collections::HashMap<u32, u64>,
}

impl Debugger {
    async fn send(&mut self, packet: &str) -> Result<String, String> {
        let reply = self.proxy.send_command(DebugserverCommand::new(packet.to_string(), Vec::new())).await
            .map_err(|e| format!("The debugger stopped answering ({e})."))?;
        Ok(reply.unwrap_or_default())
    }

    /// A register's value: from the stop reply, or asked for.
    async fn register(&mut self, stop: &Stop, number: u32) -> Result<u64, String> {
        if let Some(value) = stop.registers.get(&number) { return Ok(*value); }
        let reply = self.send(&format!("p{number:x};thread:{};", stop.thread)).await?;
        Ok(little_endian(&reply))
    }

    async fn set_register(&mut self, stop: &Stop, number: u32, value: u64) -> Result<(), String> {
        let bytes: String = value.to_le_bytes().iter().map(|b| format!("{b:02x}")).collect();
        let reply = self.send(&format!("P{number:x}={bytes};thread:{};", stop.thread)).await?;
        if reply != "OK" { return Err(format!("The debugger couldn't set a register ({reply}).")); }
        Ok(())
    }

    async fn read_memory(&mut self, address: u64, length: u64) -> Result<Vec<u8>, String> {
        let reply = self.send(&format!("m{address:x},{length:x}")).await?;
        if reply.starts_with('E') { return Err(format!("The debugger couldn't read the app's memory ({reply}).")); }
        Ok((0..reply.len() / 2).filter_map(|i| u8::from_str_radix(&reply[i * 2..i * 2 + 2], 16).ok()).collect())
    }

    /// Writes `bytes` at `address` in packets of up to 1 KB.
    async fn write_memory(&mut self, address: u64, bytes: &[u8]) -> Result<(), String> {
        for (i, chunk) in bytes.chunks(1024).enumerate() {
            let hex: String = chunk.iter().map(|b| format!("{b:02x}")).collect();
            let at = address + (i * 1024) as u64;
            let reply = self.send(&format!("M{at:x},{:x}:{hex}", chunk.len())).await?;
            if reply != "OK" { return Err(format!("The debugger couldn't write the app's memory ({reply}).")); }
        }
        Ok(())
    }

    /// Makes a region usable for compiled code: allocated (read and execute) when `address` is
    /// 0, then each page written through the debugger, which TXM allows. Returns the address.
    async fn prepare_region(&mut self, address: u64, length: u64) -> Result<u64, String> {
        if length == 0 { return Ok(address); }
        let address = if address == 0 {
            let reply = self.send(&format!("_M{length:x},rx")).await?;
            let allocated = u64::from_str_radix(reply.trim(), 16)
                .map_err(|_| format!("The debugger couldn't allocate memory for the app ({reply})."))?;
            if allocated == 0 { return Err("The debugger couldn't allocate memory for the app.".into()); }
            allocated
        } else { address };
        // One byte per page, sent in batches without waiting for each answer.
        let first = address & !(PAGE - 1);
        let pages: Vec<u64> = (0..(address + length - first).div_ceil(PAGE)).map(|i| first + i * PAGE).collect();
        for batch in pages.chunks(128) {
            let mut raw = Vec::new();
            for page in batch {
                let body = format!("M{page:x},1:69");
                let sum = body.bytes().fold(0u8, |s, b| s.wrapping_add(b));
                raw.extend_from_slice(format!("${body}#{sum:02x}").as_bytes());
            }
            self.proxy.send_raw(&raw).await.map_err(|e| format!("The debugger stopped answering ({e})."))?;
            for _ in batch {
                let reply = self.proxy.read_response().await.map_err(|e| format!("The debugger stopped answering ({e})."))?;
                if reply.as_deref() != Some("OK") {
                    return Err(format!("The debugger couldn't prepare the app's memory ({}).", reply.unwrap_or_default()));
                }
            }
        }
        Ok(address)
    }
}

/// Reads a register value as the stop reply gives it: little-endian hex bytes.
fn little_endian(hex: &str) -> u64 {
    let mut bytes = [0u8; 8];
    for (i, byte) in bytes.iter_mut().enumerate() {
        if let Some(pair) = hex.get(i * 2..i * 2 + 2) { *byte = u8::from_str_radix(pair, 16).unwrap_or(0); }
    }
    u64::from_le_bytes(bytes)
}

/// Parses a stop reply ("T05thread:1a;00:…;20:…;"). None when the app has ended (W or X).
fn parse_stop(reply: &str) -> Result<Option<Stop>, String> {
    if reply.starts_with('W') || reply.starts_with('X') { return Ok(None); }
    if !(reply.starts_with('T') || reply.starts_with('S')) || reply.len() < 3 {
        return Err(format!("The debugger answered unexpectedly ({reply})."));
    }
    let signal = u8::from_str_radix(&reply[1..3], 16).unwrap_or(0);
    let mut stop = Stop { signal, thread: String::new(), registers: Default::default() };
    for field in reply[3..].split(';') {
        let Some((key, value)) = field.split_once(':') else { continue };
        if key == "thread" {
            stop.thread = value.to_string();
        } else if let Ok(number) = u32::from_str_radix(key, 16) {
            if key.len() == 2 { stop.registers.insert(number, little_endian(value)); }
        }
    }
    Ok(Some(stop))
}

/// Keeps the tunnel's heartbeat going until `stop` is set.
async fn heartbeat(request: Value, stop: Arc<AtomicBool>) {
    let Ok((mut adapter, mut handshake)) = tunnel(&request).await else { return };
    let Ok(mut client) = HeartbeatClient::connect_rsd(&mut adapter, &mut handshake).await else { return };
    let mut interval = 2;
    while !stop.load(Ordering::Relaxed) {
        match client.get_marco(interval).await {
            Ok(next) => interval = next.clamp(1, 3),
            Err(_) => return,
        }
        if client.send_polo().await.is_err() { return; }
    }
}

/// Installs the Developer Disk Image when it isn't: the debugger is on it.
async fn ensure_ddi(adapter: &mut idevice::tcp::handle::AdapterHandle, handshake: &mut idevice::rsd::RsdHandshake,
                    request: &Value, asker: Asker) -> Result<(), String> {
    if idevice::cryptexd::installed_ddi(adapter, handshake).await.map_err(|e| format!("The phone's disk images couldn't be checked ({e})."))?.is_some() {
        return Ok(());
    }
    asker.tell(json!({ "type": "progress", "stage": "Installing developer tools", "fraction": 0.0 }));
    let directory = std::path::PathBuf::from(required(request, "ddi")?);
    let read = |name: &str| std::fs::read(directory.join(name)).map_err(|e| format!("The Developer Disk Image is incomplete ({name}: {e})."));
    let manifest: plist::Dictionary = plist::from_bytes(&read("BuildManifest.plist")?)
        .map_err(|e| format!("The Developer Disk Image's manifest couldn't be read ({e})."))?;
    let identity = idevice::tss::select_cryptex_build_identity(&manifest)
        .map_err(|e| format!("The Developer Disk Image doesn't fit this iOS ({e})."))?.clone();
    let assets = idevice::cryptexd::Cryptex1Assets::from_parts(
        read("Image.dmg")?, read("Image.dmg.trustcache")?, read("Image.dmg.cryptex_info")?, read("Image.dmg.root_hash")?, identity);
    idevice::cryptexd::install_ddi(adapter, handshake, &assets).await
        .map_err(|e| format!("The Developer Disk Image couldn't be installed ({e}). Apple has to approve it for this phone, so it needs the internet."))?;
    Ok(())
}

/// Launches `bundleId` with JIT. With `txm`, stays attached answering the app's requests until
/// it detaches or ends; `seconds` caps the wait.
pub(crate) async fn launch(request: &Value, asker: Asker) -> Result<Value, String> {
    let bundle_id = required(request, "bundleId")?;
    let txm = request.get("txm").and_then(Value::as_bool).unwrap_or(true);
    let limit = Duration::from_secs(request.get("seconds").and_then(Value::as_u64).unwrap_or(1800));

    asker.tell(json!({ "type": "progress", "stage": "Connecting", "fraction": 0.0 }));
    let (mut adapter, mut handshake) = tunnel(request).await?;
    ensure_ddi(&mut adapter, &mut handshake, request, asker).await?;

    asker.tell(json!({ "type": "progress", "stage": "Launching", "fraction": 0.0 }));
    let mut server = RemoteServerClient::connect_rsd(&mut adapter, &mut handshake).await
        .map_err(|e| format!("The phone's developer services couldn't be reached ({e}). Is the Developer Disk Image installed?"))?;
    let pid = {
        let mut control = ProcessControlClient::new(&mut server).await.map_err(|e| format!("The phone wouldn't launch apps ({e})."))?;
        control.launch_app(bundle_id.clone(), None, None, true, true).await
            .map_err(|e| format!("{bundle_id} couldn't be launched ({e}). Is it installed, and is the phone unlocked?"))?
    };

    let proxy = DebugProxyClient::connect_rsd(&mut adapter, &mut handshake).await
        .map_err(|e| format!("The phone's debugger couldn't be reached ({e})."))?;
    let mut debugger = Debugger { proxy };
    debugger.proxy.send_ack().await.ok();
    debugger.proxy.send_ack().await.ok();
    debugger.send("QStartNoAckMode").await?;
    debugger.proxy.set_ack_mode(false);

    let attached = debugger.send(&format!("vAttach;{pid:x}")).await?;
    if attached.starts_with('E') {
        return Err(format!("The debugger couldn't attach to {bundle_id} ({attached})."));
    }
    if !txm {
        debugger.send("D").await.ok();
        return Ok(json!({ "pid": pid, "requests": 0 }));
    }

    asker.tell(json!({ "type": "progress", "stage": "Waiting for the app", "fraction": 0.0 }));
    let stop_heartbeat = Arc::new(AtomicBool::new(false));
    tokio::spawn(heartbeat(request.clone(), stop_heartbeat.clone()));
    let result = tokio::time::timeout(limit, serve(&mut debugger, attached, asker)).await;
    stop_heartbeat.store(true, Ordering::Relaxed);
    match result {
        Ok(Ok(requests)) => Ok(json!({ "pid": pid, "requests": requests })),
        Ok(Err(error)) => Err(error),
        Err(_) => {
            debugger.proxy.send_raw(&[0x03]).await.ok();
            tokio::time::sleep(Duration::from_millis(200)).await;
            debugger.send("D").await.ok();
            Ok(json!({ "pid": pid, "requests": -1 }))
        }
    }
}

/// Answers the app's requests until it detaches or ends. Returns how many were answered.
async fn serve(debugger: &mut Debugger, attached: String, asker: Asker) -> Result<i64, String> {
    let mut requests = 0i64;
    // Amethyst's extension (a script sent first) makes 0x69 prepare a region; before it, 0x69
    // gets the answer that says the debugger knows the newer requests.
    let mut extended = false;
    let mut detach_after_first = false;
    // vAttach stops the app; it starts running at the first "c".
    let _ = parse_stop(&attached)?;
    let mut reply = debugger.send("c").await?;
    loop {
        let Some(stop) = parse_stop(&reply)? else { return Ok(requests) };
        let pc = debugger.register(&stop, 0x20).await?;
        let instruction = debugger.read_memory(pc, 4).await?;
        let instruction = u32::from_le_bytes(instruction.get(..4).and_then(|b| b.try_into().ok()).unwrap_or([0; 4]));
        if instruction & 0xFFE0_001F != 0xD420_0000 {
            // Not a request (a real signal): the app gets it.
            reply = debugger.send(&format!("vCont;S{:02x}:{}", stop.signal, stop.thread)).await?;
            continue;
        }
        let immediate = (instruction >> 5) & 0xFFFF;
        debugger.set_register(&stop, 0x20, pc + 4).await?;
        let x0 = debugger.register(&stop, 0x00).await?;
        let x1 = debugger.register(&stop, 0x01).await?;
        requests += 1;
        asker.tell(json!({ "type": "progress", "stage": "Answering the app", "fraction": 0.0, "requests": requests }));
        match immediate {
            0xf00d => {
                let command = debugger.register(&stop, 0x10).await?;
                match command {
                    0 => { debugger.send("D").await.ok(); return Ok(requests); }
                    1 => {
                        let address = debugger.prepare_region(x0, x1).await?;
                        debugger.set_register(&stop, 0x00, address).await?;
                    }
                    2 => extended = true,
                    3 => detach_after_first = x0 != 0,
                    4 => {
                        let first = x0 & !(PAGE - 1);
                        let bytes = debugger.read_memory(first, (x0 + x1 - first).div_ceil(PAGE) * PAGE).await?;
                        debugger.write_memory(first, &bytes).await?;
                    }
                    _ => {}
                }
            }
            0x68 => extended = true,
            0x69 if extended => {
                let address = debugger.prepare_region(0, x0).await?;
                debugger.set_register(&stop, 0x00, address).await?;
                if detach_after_first {
                    // Detaching from the stopped app lets it carry on.
                    debugger.send("D").await.ok();
                    return Ok(requests);
                }
            }
            0x69 => debugger.set_register(&stop, 0x00, 0x6900_00E0).await?,
            _ => {}
        }
        reply = debugger.send("c").await?;
    }
}
