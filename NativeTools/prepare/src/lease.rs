//! Keeps Mobile Studio installed: renews its 7-day provisioning profile and installs new builds
//! of itself, on the phone, without a computer.
//!
//! - Apple's developer services (sign-in, profiles, signing) come from Plume Impactor's
//!   plume_core and plume_utils, the tool the app is sideloaded with.
//! - The phone's own install services are reached through idevice: the app connects to the
//!   phone's Remote Pairing service through a loopback VPN (LocalDevVPN, 10.7.0.1) with a
//!   pairing file, opens the encrypted tunnel and talks to misagent (profiles) and
//!   installation_proxy (apps) over it.
//!
//! One C entry point takes a JSON request and returns a JSON reply; questions for the user (the
//! 2FA code) and progress go through a callback.

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::time::Duration;

use base64::Engine;
use serde_json::{json, Value};

use idevice::remote_pairing::{connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::RsdService;
use plume_core::auth::{Account, LoginState};
use plume_core::developer::DeveloperSession;
use apple_codesign::AppleCertificate;
use plume_core::{AnisetteConfiguration, CertificateIdentity, MobileProvision};
use plume_utils::{Bundle, PlistInfoTrait, Signer, SignerMode, SignerOptions};

/// Asks the app something (or tells it something). `event` is JSON; an answer, if any, is
/// written to `reply` (NUL-terminated). Returns 0 when answered, anything else to cancel.
pub type Callback = extern "C" fn(context: *mut c_void, event: *const c_char, reply: *mut c_char, capacity: usize) -> i32;

#[derive(Clone, Copy)]
pub(crate) struct Asker {
    callback: Option<Callback>,
    context: *mut c_void,
}
// The app's callback may be called from any thread.
unsafe impl Send for Asker {}
unsafe impl Sync for Asker {}

impl Asker {
    fn ask(&self, event: Value) -> Option<String> {
        let callback = self.callback?;
        let event = CString::new(event.to_string()).ok()?;
        let mut reply = vec![0u8; 512];
        let answered = callback(self.context, event.as_ptr(), reply.as_mut_ptr() as *mut c_char, reply.len());
        if answered != 0 {
            return None;
        }
        let end = reply.iter().position(|&b| b == 0).unwrap_or(reply.len());
        Some(String::from_utf8_lossy(&reply[..end]).trim().to_string())
    }

    pub(crate) fn tell(&self, event: Value) {
        let _ = self.ask(event);
    }
}

pub(crate) fn text(request: &Value, key: &str) -> String {
    request.get(key).and_then(Value::as_str).unwrap_or_default().to_string()
}

pub(crate) fn required(request: &Value, key: &str) -> Result<String, String> {
    let value = text(request, key);
    if value.is_empty() { Err(format!("{key} is missing")) } else { Ok(value) }
}

fn anisette(request: &Value) -> Result<AnisetteConfiguration, String> {
    let directory = PathBuf::from(required(request, "dataDir")?);
    std::fs::create_dir_all(&directory).map_err(|e| format!("Couldn't make {}: {e}", directory.display()))?;
    let mut configuration = AnisetteConfiguration::new().set_configuration_path(directory);
    let server = text(request, "anisetteServer");
    if !server.is_empty() {
        configuration = configuration.set_anisette_url(server);
    }
    Ok(configuration)
}

// MARK: - Apple ID

/// Signs in to Apple (with 2FA through the callback) and returns what's kept to use the
/// developer services later without the password: the account's DSID and Xcode token.
///
/// This is plume_core's Account::login loop, with two changes. Waiting for the user's code
/// happens off the async runtime (spawn_blocking): plume_core's loop asks for the code inline,
/// which froze the runtime for as long as the prompt was up, and the request that makes Apple
/// send the code didn't finish until sign-in was cancelled (the code arrived the moment it was).
/// And each step is reported and has a time limit, so a stuck step says which it is.
async fn login(request: &Value, asker: Asker) -> Result<Value, String> {
    let email = required(request, "email")?;
    let password = required(request, "password")?;
    let configuration = anisette(request)?;
    let step = |text: &str| asker.tell(json!({ "type": "step", "text": text }));

    step("Getting Apple's sign-in data…");
    let mut account = timed(90, "getting sign-in data", Account::new(configuration)).await?;
    account.client = apple_client()?;
    step("Checking the password…");
    let mut state = timed(45, "checking the password", account.login_email_pass(&email, &password)).await?;
    let mut phones: Vec<Value> = Vec::new();
    let mut phone_ids: Vec<u32> = Vec::new();

    for _ in 0..16 {
        state = match state {
            LoginState::LoggedIn => break,
            LoginState::NeedsExtraStep(extra) => {
                if account.get_pet().is_some() { break; }
                return Err(format!("Apple wants another step first ({extra}). Sign in at appleid.apple.com, then try again."));
            }
            LoginState::NeedsLogin => {
                step("Signing in with the code…");
                timed(45, "signing in with the code", account.login_email_pass(&email, &password)).await?
            }
            LoginState::NeedsDevice2FA => {
                step("Asking Apple to send a code…");
                timed(45, "asking for a code", account.send_2fa_to_devices()).await?
            }
            LoginState::NeedsSMS2FA => {
                load_phones(&account, &mut phones, &mut phone_ids).await;
                step("Asking Apple to text a code…");
                let id = phone_ids.first().copied().unwrap_or(1);
                timed(45, "asking for a text", account.send_sms_2fa_to_devices(id)).await?
            }
            LoginState::Needs2FAVerification => {
                load_phones(&account, &mut phones, &mut phone_ids).await;
                step("Waiting for the code…");
                match ask_code(asker, "device", &phones).await? {
                    Code::Sms(id) => {
                        step("Asking Apple to text a code…");
                        timed(45, "asking for a text", account.send_sms_2fa_to_devices(id)).await?
                    }
                    Code::Entered(code) => {
                        step("Checking the code…");
                        timed(45, "checking the code", account.verify_2fa(code)).await?
                    }
                }
            }
            LoginState::NeedsSMS2FAVerification(body) => {
                step("Waiting for the texted code…");
                match ask_code(asker, "sms", &phones).await? {
                    Code::Sms(id) => {
                        step("Asking Apple to text a code again…");
                        timed(45, "asking for a text", account.send_sms_2fa_to_devices(id)).await?
                    }
                    Code::Entered(code) => {
                        step("Checking the code…");
                        timed(45, "checking the code", account.verify_sms_2fa(code, body)).await?
                    }
                }
            }
        };
    }

    step("Getting the developer token…");
    let session = timed(45, "getting the developer token", DeveloperSession::using_account(account)).await?;
    step("Reading your teams…");
    let teams = timed(45, "reading your teams", session.qh_list_teams()).await?;
    let teams: Vec<Value> = teams.teams.iter().map(|t| json!({ "id": t.team_id, "name": t.name })).collect();
    Ok(json!({ "adsid": session.adsid(), "token": session.xcode_gs_token(), "teams": teams }))
}

/// The connection to Apple for signing in: like plume_core's, but HTTP/1.1 and a new connection
/// for every request. On iOS plume_core's client spoke HTTP/2 and kept connections open, and Apple
/// held back each 2FA code until that connection was used again or closed (the code arrived the
/// moment the next one was asked for, or sign-in was cancelled). Impactor on Windows, where 2FA
/// works, uses HTTP/1.1.
fn apple_client() -> Result<reqwest::Client, String> {
    const APPLE_ROOT: &[u8] = include_bytes!("apple_root.der");
    reqwest::Client::builder()
        .add_root_certificate(reqwest::Certificate::from_der(APPLE_ROOT).map_err(|e| e.to_string())?)
        .http1_only()
        .http1_title_case_headers()
        .pool_max_idle_per_host(0)
        .build()
        .map_err(|e| format!("The connection to Apple couldn't be set up: {e}"))
}

enum Code {
    Entered(String),
    Sms(u32),
}

/// Asks the user for the 2FA code without holding up the runtime (see login).
async fn ask_code(asker: Asker, method: &str, phones: &[Value]) -> Result<Code, String> {
    let event = json!({ "type": "code", "method": method, "phones": phones });
    let answer = tokio::task::spawn_blocking(move || asker.ask(event)).await
        .map_err(|e| e.to_string())?
        .filter(|a| !a.is_empty())
        .ok_or_else(|| "Sign-in was cancelled.".to_string())?;
    Ok(match answer.strip_prefix("sms:") {
        Some(id) => Code::Sms(id.parse().unwrap_or(1)),
        None => Code::Entered(answer.chars().filter(|c| c.is_ascii_digit()).collect()),
    })
}

/// The account's trusted phone numbers, for "Text me instead" (fetched once).
async fn load_phones(account: &Account, phones: &mut Vec<Value>, ids: &mut Vec<u32>) {
    if !phones.is_empty() { return; }
    if let Ok(Ok(extras)) = tokio::time::timeout(Duration::from_secs(20), account.get_auth_extras()).await {
        for p in extras.trusted_phone_numbers {
            phones.push(json!({ "id": p.id, "number": p.number_with_dial_code }));
            ids.push(p.id);
        }
    }
}

/// Runs one request to Apple with a time limit, naming the step if it fails.
async fn timed<T, E: std::fmt::Display>(seconds: u64, what: &str, future: impl std::future::Future<Output = Result<T, E>>) -> Result<T, String> {
    match tokio::time::timeout(Duration::from_secs(seconds), future).await {
        Err(_) => Err(format!("Apple didn't answer within {seconds} s ({what}). Try again.")),
        Ok(result) => result.map_err(|e| {
            let message = e.to_string();
            if message.contains("error 423") {
                "Apple has stopped texting codes to this account for now (too many were asked for). Try again in a few hours.".to_string()
            } else {
                format!("{message} ({what})")
            }
        }),
    }
}

async fn session(request: &Value) -> Result<DeveloperSession, String> {
    let adsid = required(request, "adsid")?;
    let token = required(request, "token")?;
    DeveloperSession::new(adsid, token, anisette(request)?).await
        .map_err(|e| format!("Apple didn't accept the saved sign-in ({e}). Sign in again."))
}

async fn team(session: &DeveloperSession, request: &Value) -> Result<String, String> {
    let wanted = text(request, "team");
    let teams = session.qh_list_teams().await.map_err(|e| e.to_string())?.teams;
    if !wanted.is_empty() {
        if teams.iter().any(|t| t.team_id == wanted) {
            return Ok(wanted);
        }
        return Err(format!("This Apple ID isn't in team {wanted}, the team Mobile Studio is signed with. Sign in with the Apple ID you sideloaded it with."));
    }
    teams.first().map(|t| t.team_id.clone()).ok_or_else(|| "This Apple ID has no developer team.".to_string())
}

// MARK: - Profiles

/// A fresh provisioning profile for the app (`bundleId`): Apple's free profiles last 7 days.
async fn profile(request: &Value) -> Result<Value, String> {
    let session = session(request).await?;
    let team = team(&session, request).await?;
    let bundle_id = required(request, "bundleId")?;
    let app_id = match session.qh_get_app_id(&team, &bundle_id).await.map_err(|e| e.to_string())? {
        Some(id) => id,
        None => {
            let name = { let n = text(request, "name"); if n.is_empty() { "Mobile Studio".to_string() } else { n } };
            session.qh_ensure_app_id(&team, &name, &bundle_id).await.map_err(|e| e.to_string())?;
            session.qh_get_app_id(&team, &bundle_id).await.map_err(|e| e.to_string())?
                .ok_or_else(|| format!("Apple has no app ID {bundle_id}."))?
        }
    };
    let response = session.qh_get_profile(&team, &app_id.app_id_id).await.map_err(|e| e.to_string())?;
    let data: Vec<u8> = response.provisioning_profile.encoded_profile.as_ref().to_vec();
    let provision = MobileProvision::load_with_bytes(data.clone()).map_err(|e| e.to_string())?;
    Ok(json!({
        "team": team,
        "profile": base64::engine::general_purpose::STANDARD.encode(&data),
        "expires": provision.expiration_date().to_xml_format(),
    }))
}

// MARK: - The phone's own services

/// Opens the encrypted tunnel to the phone's services through the loopback VPN.
pub(crate) async fn tunnel(request: &Value) -> Result<(AdapterHandle, RsdHandshake), String> {
    let pairing_path = required(request, "pairing")?;
    let bytes = std::fs::read(&pairing_path).map_err(|e| format!("The pairing file couldn't be read: {e}"))?;
    let mut pairing = RpPairingFile::from_bytes(&bytes)
        .map_err(|e| format!("That isn't a remote pairing (RPPairing) file: {e}"))?;
    let address: IpAddr = text(request, "address").parse().unwrap_or_else(|_| IpAddr::from([10, 7, 0, 1]));
    let port = request.get("port").and_then(Value::as_u64).filter(|p| *p > 0 && *p < 65536).unwrap_or(49152) as u16;
    let host = { let h = text(request, "hostname"); if h.is_empty() { "Mobile Studio".to_string() } else { h } };
    let target = SocketAddr::new(address, port);

    let not_reached = |e: String| format!("Couldn't reach the phone's install service at {target} ({e}). Is LocalDevVPN on?");
    let stream = tokio::time::timeout(Duration::from_secs(6), tokio::net::TcpStream::connect(target)).await
        .map_err(|_| not_reached("timed out".into()))?
        .map_err(|e| not_reached(e.to_string()))?;
    let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), &host);
    tokio::time::timeout(Duration::from_secs(20), client.connect(&mut pairing, || async { String::new() })).await
        .map_err(|_| "The phone didn't answer the pairing check.".to_string())?
        .map_err(|e| format!("The phone didn't accept the pairing file ({e}). Make a new one."))?;

    let tunnel_port = client.create_tcp_listener().await.map_err(|e| format!("The tunnel couldn't be opened: {e}"))?;
    let tunnel_stream = tokio::net::TcpStream::connect(SocketAddr::new(address, tunnel_port)).await
        .map_err(|e| format!("The tunnel couldn't be opened: {e}"))?;
    let tunnel = connect_tls_psk_tunnel_native(Box::new(tunnel_stream), client.encryption_key()).await
        .map_err(|e| format!("The tunnel couldn't be opened: {e}"))?;
    let client_ip: IpAddr = tunnel.info.client_address.parse().map_err(|e| format!("{e}"))?;
    let server_ip: IpAddr = tunnel.info.server_address.parse().map_err(|e| format!("{e}"))?;
    let mtu = tunnel.info.mtu as usize;
    let rsd_port = tunnel.info.server_rsd_port;
    let mut adapter = idevice::tcp::adapter::Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    let rsd = adapter.connect(rsd_port).await.map_err(|e| format!("The phone's service list couldn't be read: {e}"))?;
    let handshake = RsdHandshake::new(rsd).await.map_err(|e| format!("The phone's service list couldn't be read: {e}"))?;
    Ok((adapter, handshake))
}

/// Checks the tunnel opens (LocalDevVPN on, pairing file accepted).
async fn probe(request: &Value) -> Result<Value, String> {
    tunnel(request).await?;
    Ok(json!({}))
}

/// Installs a provisioning profile on the phone: the app keeps running with the new expiry,
/// nothing is reinstalled.
async fn install_profile(request: &Value) -> Result<Value, String> {
    let profile = base64::engine::general_purpose::STANDARD.decode(required(request, "profile")?)
        .map_err(|e| format!("The profile is damaged: {e}"))?;
    let (mut adapter, mut handshake) = tunnel(request).await?;
    let mut misagent = idevice::misagent::MisagentClient::connect_rsd(&mut adapter, &mut handshake).await
        .map_err(|e| format!("The phone's profile service couldn't be reached: {e}"))?;
    misagent.install(profile).await.map_err(|e| format!("The phone didn't take the profile: {e}"))?;
    Ok(json!({}))
}

// MARK: - Other apps

/// The apps on the phone signed by this team (sideloaded with this Apple ID), with when their
/// profiles run out and the bundle IDs those profiles are for (the app's and its extensions').
async fn list_apps(request: &Value) -> Result<Value, String> {
    let team = text(request, "team");
    let (mut adapter, mut handshake) = tunnel(request).await?;
    let mut misagent = idevice::misagent::MisagentClient::connect_rsd(&mut adapter, &mut handshake).await
        .map_err(|e| format!("The phone's profile service couldn't be reached: {e}"))?;
    let profiles = misagent.copy_all().await.map_err(|e| format!("The phone's profiles couldn't be read: {e}"))?;
    // (bundle ID, expiry) of each of this team's profiles.
    let mut profiled: Vec<(String, String)> = Vec::new();
    for data in profiles {
        let Ok(profile) = MobileProvision::load_with_bytes(data) else { continue };
        let profile_team = profile.entitlements().get("com.apple.developer.team-identifier").and_then(|v| v.as_string()).unwrap_or("");
        if !team.is_empty() && profile_team != team { continue; }
        if let Some(id) = profile.bundle_id() {
            profiled.push((id, profile.expiration_date().to_xml_format()));
        }
    }
    let mut proxy = idevice::installation_proxy::InstallationProxyClient::connect_rsd(&mut adapter, &mut handshake).await
        .map_err(|e| format!("The phone's app list couldn't be reached: {e}"))?;
    let installed = proxy.get_apps(Some("User"), None).await.map_err(|e| format!("The phone's apps couldn't be listed: {e}"))?;
    let mut apps = Vec::new();
    for (bundle_id, info) in installed {
        let field = |key: &str| info.as_dictionary().and_then(|d| d.get(key)).and_then(|v| v.as_string()).unwrap_or("").to_string();
        let extension_prefix = format!("{bundle_id}.");
        let mine: Vec<&(String, String)> = profiled.iter()
            .filter(|(id, _)| *id == bundle_id || id.starts_with(&extension_prefix))
            .collect();
        // The app's own profile: one signed by this team means it was sideloaded with it.
        let Some(expires) = mine.iter().filter(|(id, _)| *id == bundle_id).map(|(_, e)| e.clone()).max() else { continue };
        let mut ids: Vec<String> = mine.iter().map(|(id, _)| id.clone()).collect();
        ids.sort();
        ids.dedup();
        let mut name = field("CFBundleDisplayName");
        if name.is_empty() { name = field("CFBundleName"); }
        if name.is_empty() { name = bundle_id.clone(); }
        apps.push(json!({
            "bundleId": bundle_id,
            "name": name,
            "version": field("CFBundleShortVersionString"),
            "expires": expires,
            "profileIds": ids,
        }));
    }
    Ok(json!({ "apps": apps }))
}

// MARK: - Installing

/// Signs an app (an unpacked .app) with the user's certificate and fresh profiles, and installs
/// it. With `bundleId`, it's signed as that app and replaces it (Mobile Studio updating itself, or
/// a new build of an app that's already on the phone; iOS closes the app it replaces). Without,
/// it gets its own ID with the team's on the end, as Impactor does, and is installed as a new app.
async fn update(request: &Value, asker: Asker) -> Result<Value, String> {
    let app = PathBuf::from(required(request, "app")?);
    let bundle_id = text(request, "bundleId");
    let p12 = base64::engine::general_purpose::STANDARD.decode(required(request, "p12")?)
        .map_err(|e| format!("The certificate is damaged: {e}"))?;
    let password = text(request, "password");

    asker.tell(json!({ "type": "progress", "stage": "Signing", "fraction": 0.0 }));
    let session = session(request).await?;
    let team = team(&session, request).await?;
    let (certificate, key) = crate::identity(&p12, &password)?;
    if certificate.apple_team_id().as_deref() != Some(team.as_str()) {
        return Err(format!("The certificate in Settings › Running › Programs from Extensions isn't team {team}'s. Import the one Mobile Studio is signed with (Impactor › Settings › Export P12)."));
    }
    let identity = CertificateIdentity {
        cert: Some(certificate),
        key: Some(Box::new(key)),
        machine_id: None,
        serial_number: None,
        p12_data: None,
        new: false,
    };
    let bundle = Bundle::new(app.clone()).map_err(|e| format!("The new build couldn't be read: {e}"))?;
    let custom_identifier = if bundle_id.is_empty() { None } else { Some(bundle_id.clone()) };
    let options = SignerOptions { mode: SignerMode::Pem, custom_identifier, ..Default::default() };
    let mut signer = Signer::new(Some(identity), options);
    signer.modify_bundle(&bundle, &Some(team.clone())).await.map_err(|e| format!("The new build couldn't be prepared: {e}"))?;
    let bundle = Bundle::new(app.clone()).map_err(|e| format!("The new build couldn't be read: {e}"))?;
    let signed_id = bundle.get_bundle_identifier().unwrap_or_default();
    if !bundle_id.is_empty() && signed_id != bundle_id {
        return Err(format!("The new build's bundle ID isn't {bundle_id}."));
    }
    signer.register_bundle(&bundle, &session, &team, true).await.map_err(|e| format!("Apple didn't give a profile for the new build: {e}"))?;
    signer.sign_bundle(&bundle).await.map_err(|e| format!("The new build couldn't be signed: {e}"))?;

    asker.tell(json!({ "type": "progress", "stage": "Installing", "fraction": 0.0 }));
    let (mut adapter, mut handshake) = tunnel(request).await?;
    let progress = |(percent, asker): (u64, Asker)| async move {
        asker.tell(json!({ "type": "progress", "stage": "Installing", "fraction": percent as f64 / 100.0 }));
    };
    idevice::utils::installation::upgrade_package_with_callback_rsd(&mut adapter, &mut handshake, &app, None, progress, asker).await
        .map_err(|e| format!("The phone didn't install the new build: {e}"))?;
    Ok(json!({ "bundleId": signed_id }))
}

/// Unpacks an .ipa into `into` and returns the .app inside it.
fn unpack(request: &Value) -> Result<Value, String> {
    let ipa = required(request, "ipa")?;
    let into = PathBuf::from(required(request, "into")?);
    let _ = std::fs::remove_dir_all(&into);
    std::fs::create_dir_all(&into).map_err(|e| e.to_string())?;
    let file = std::fs::File::open(&ipa).map_err(|e| format!("The download couldn't be opened: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("The download isn't an .ipa: {e}"))?;
    archive.extract(&into).map_err(|e| format!("The download couldn't be unpacked: {e}"))?;
    // A GitHub artifact is a zip with the .ipa in it.
    if !into.join("Payload").exists() {
        let ipa = std::fs::read_dir(&into).map_err(|e| e.to_string())?
            .filter_map(Result::ok)
            .map(|e| e.path())
            .find(|p| p.extension().is_some_and(|x| x == "ipa"))
            .ok_or_else(|| "The download has no .ipa in it.".to_string())?;
        let inner = std::fs::File::open(&ipa).map_err(|e| e.to_string())?;
        zip::ZipArchive::new(inner).and_then(|mut a| a.extract(&into)).map_err(|e| format!("The .ipa couldn't be unpacked: {e}"))?;
        let _ = std::fs::remove_file(&ipa);
    }
    let payload = into.join("Payload");
    let app = std::fs::read_dir(&payload).map_err(|_| "The .ipa has no Payload folder.".to_string())?
        .filter_map(Result::ok)
        .map(|e| e.path())
        .find(|p| p.extension().is_some_and(|x| x == "app"))
        .ok_or_else(|| "The .ipa has no app in it.".to_string())?;
    Ok(json!({ "app": app.to_string_lossy() }))
}

/// Reads a provisioning profile (the app's embedded one, say): its expiry and team.
fn read_profile(request: &Value) -> Result<Value, String> {
    let path = required(request, "path")?;
    let provision = MobileProvision::load_with_path(Path::new(&path)).map_err(|e| e.to_string())?;
    Ok(json!({ "expires": provision.expiration_date().to_xml_format(), "bundleId": provision.bundle_id() }))
}

async fn run(request: Value, asker: Asker) -> Result<Value, String> {
    match text(&request, "op").as_str() {
        "login" => login(&request, asker).await,
        "profile" => profile(&request).await,
        "probe" => probe(&request).await,
        "installProfile" => install_profile(&request).await,
        "update" => update(&request, asker).await,
        "listApps" => list_apps(&request).await,
        "launchJIT" => crate::jit::launch(&request, asker).await,
        "unpack" => unpack(&request),
        "readProfile" => read_profile(&request),
        other => Err(format!("Unknown operation {other}")),
    }
}

fn reply(result: Result<Value, String>) -> *mut c_char {
    let value = match result {
        Ok(mut value) => {
            if let Some(object) = value.as_object_mut() { object.insert("ok".into(), Value::Bool(true)); }
            value
        }
        Err(message) => json!({ "error": message }),
    };
    CString::new(value.to_string()).unwrap_or_default().into_raw()
}

/// C entry point: runs one request (JSON with "op") and returns the JSON reply, which the
/// caller frees with dc_lease_free. Blocks until done: call it off the main thread.
///
/// # Safety
/// `request` must be a NUL-terminated string; `callback` may be null.
#[no_mangle]
pub unsafe extern "C" fn dc_lease_call(request: *const c_char, callback: Option<Callback>, context: *mut c_void) -> *mut c_char {
    let request = if request.is_null() { String::new() } else { CStr::from_ptr(request).to_string_lossy().into_owned() };
    let asker = Asker { callback, context };
    // Both of rustls's crypto backends end up in the build (ring and aws-lc), and then it won't
    // pick one by itself: it panics at the first TLS connection. Impactor's apps do the same.
    let _ = rustls::crypto::ring::default_provider().install_default();
    let result = std::panic::catch_unwind(move || {
        let request: Value = serde_json::from_str(&request).map_err(|e| format!("Bad request: {e}"))?;
        let runtime = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build()
            .map_err(|e| e.to_string())?;
        runtime.block_on(run(request, asker))
    });
    reply(result.unwrap_or_else(|panic| {
        let reason = panic.downcast_ref::<&str>().map(|s| s.to_string())
            .or_else(|| panic.downcast_ref::<String>().cloned())
            .unwrap_or_default();
        Err(format!("It failed unexpectedly: {reason}"))
    }))
}

/// Frees a reply from dc_lease_call.
///
/// # Safety
/// `reply` must come from dc_lease_call, once.
#[no_mangle]
pub unsafe extern "C" fn dc_lease_free(reply: *mut c_char) {
    if !reply.is_null() {
        drop(CString::from_raw(reply));
    }
}
