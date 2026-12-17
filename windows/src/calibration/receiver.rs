//! The native exporters' small authenticated OTLP/HTTP JSON surface. A socket deadline and a
//! maximum header/body length are enforced before any bytes are delivered to the telemetry store.

use super::telemetry::{IngestError, Signal, TelemetryStore, MAX_BYTES};
use std::collections::BTreeMap;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

pub const PORT: u16 = 4319;
const MAX_HEADERS: usize = 8192;
const TIMEOUT: Duration = Duration::from_secs(5);

pub struct NativeTelemetryServer {
    stop: Arc<AtomicBool>,
    worker: Option<JoinHandle<()>>,
}

impl NativeTelemetryServer {
    pub fn start(token: &str, store: &Arc<Mutex<TelemetryStore>>) -> io::Result<Self> {
        if !valid_token(token) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Invalid local telemetry token",
            ));
        }
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, PORT))?;
        listener.set_nonblocking(true)?;
        let stop = Arc::new(AtomicBool::new(false));
        let worker = {
            let stop = Arc::clone(&stop);
            let token = format!("Bearer {token}");
            let store = Arc::clone(store);
            thread::Builder::new()
                .name("local-plan-telemetry".into())
                .spawn(move || serve(listener, &token, &store, &stop))?
        };
        Ok(Self {
            stop,
            worker: Some(worker),
        })
    }
}

impl Drop for NativeTelemetryServer {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Release);
        if let Some(worker) = self.worker.take() {
            worker.thread().unpark();
        }
    }
}

pub fn valid_token(token: &str) -> bool {
    (32..=256).contains(&token.len())
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn serve(listener: TcpListener, bearer: &str, store: &Mutex<TelemetryStore>, stop: &AtomicBool) {
    while !stop.load(Ordering::Acquire) {
        match listener.accept() {
            Ok((mut stream, remote)) if remote.ip().is_loopback() => {
                let code = handle(&mut stream, bearer, store, stop);
                let _ = respond(&mut stream, code);
            }
            Ok(_) => {}
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                thread::park_timeout(Duration::from_millis(100))
            }
            Err(_) => break,
        }
    }
}

fn respond(stream: &mut TcpStream, code: u16) -> io::Result<()> {
    stream.set_write_timeout(Some(Duration::from_millis(500)))?;
    let (reason, body) = match code {
        200 => ("OK", "{}"),
        401 => ("Unauthorized", ""),
        404 => ("Not Found", ""),
        413 => ("Payload Too Large", ""),
        415 => ("Unsupported Media Type", ""),
        431 => ("Request Header Fields Too Large", ""),
        503 => ("Unavailable", ""),
        _ => ("Bad Request", ""),
    };
    write!(stream, "HTTP/1.1 {code} {reason}\r\nConnection: close\r\nCache-Control: no-store\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len())
}

fn handle(
    stream: &mut TcpStream,
    bearer: &str,
    store: &Mutex<TelemetryStore>,
    stop: &AtomicBool,
) -> u16 {
    let deadline = Instant::now() + TIMEOUT;
    let (signal, body) = match request(stream, bearer, deadline, stop) {
        Ok(receipt) => receipt,
        Err(status) => return status,
    };
    ingest_request(store, stop, signal, &body)
}

fn ingest_request(
    store: &Mutex<TelemetryStore>,
    stop: &AtomicBool,
    signal: Signal,
    body: &[u8],
) -> u16 {
    let Ok(mut store) = store.try_lock() else {
        return 503;
    };
    if stop.load(Ordering::Acquire) {
        return 503;
    }
    match store.ingest(body, signal, crate::util::now_secs()) {
        Ok(_) => 200,
        Err(IngestError::Disabled) => 404,
        Err(_) => 400,
    }
}

fn receive(
    stream: &mut TcpStream,
    bytes: &mut [u8],
    deadline: Instant,
    stop: &AtomicBool,
) -> Result<usize, u16> {
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() || stop.load(Ordering::Acquire) {
            return Err(400);
        }
        stream
            .set_read_timeout(Some(remaining.min(Duration::from_millis(250))))
            .map_err(|_| 400u16)?;
        match stream.read(bytes) {
            Ok(0) => return Err(400),
            Ok(n) => return Ok(n),
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock
                        | io::ErrorKind::TimedOut
                        | io::ErrorKind::Interrupted
                ) => {}
            Err(_) => return Err(400),
        }
    }
}

fn request(
    stream: &mut TcpStream,
    bearer: &str,
    deadline: Instant,
    stop: &AtomicBool,
) -> Result<(Signal, Vec<u8>), u16> {
    let mut buffered = Vec::with_capacity(MAX_HEADERS);
    let mut buffer = [0u8; 8192];
    let header_at = loop {
        let n = receive(stream, &mut buffer, deadline, stop)?;
        buffered.extend_from_slice(&buffer[..n]);
        if let Some(index) = buffered.windows(4).position(|w| w == b"\r\n\r\n") {
            if index + 4 > MAX_HEADERS {
                return Err(431);
            }
            break index;
        }
        if buffered.len() >= MAX_HEADERS {
            return Err(431);
        }
    };
    let header = std::str::from_utf8(&buffered[..header_at]).map_err(|_| 400u16)?;
    let (signal, length, expect) = parse_header(header, bearer)?;
    let mut body = buffered.split_off(header_at + 4);
    if body.len() > length {
        return Err(400);
    }
    if expect && body.is_empty() {
        stream
            .set_write_timeout(Some(Duration::from_millis(500)))
            .map_err(|_| 400u16)?;
        stream
            .write_all(b"HTTP/1.1 100 Continue\r\n\r\n")
            .map_err(|_| 400u16)?;
    }
    while body.len() < length {
        let n = receive(stream, &mut buffer, deadline, stop)?;
        if body.len() + n > length {
            return Err(400);
        }
        body.extend_from_slice(&buffer[..n]);
    }
    Ok((signal, body))
}

fn parse_header(header: &str, bearer: &str) -> Result<(Signal, usize, bool), u16> {
    if !header.is_ascii()
        || header
            .bytes()
            .any(|b| b.is_ascii_control() && !matches!(b, b'\t' | b'\r' | b'\n'))
    {
        return Err(400);
    }
    let mut lines = header.split("\r\n");
    let mut first = lines.next().ok_or(400u16)?.split(' ');
    let signal = match (first.next(), first.next(), first.next(), first.next()) {
        (Some("POST"), Some("/v1/metrics"), Some("HTTP/1.1" | "HTTP/1.0"), None) => Signal::Metrics,
        (Some("POST"), Some("/v1/logs"), Some("HTTP/1.1" | "HTTP/1.0"), None) => Signal::Logs,
        _ => return Err(404),
    };
    let mut values = BTreeMap::new();
    for line in lines {
        let (name, value) = line.split_once(':').ok_or(400u16)?;
        if name.is_empty()
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b))
            || value.contains(['\r', '\n'])
            || values
                .insert(name.to_ascii_lowercase(), value.trim())
                .is_some()
        {
            return Err(400);
        }
    }
    if !values
        .get("authorization")
        .is_some_and(|s| crate::sync::constant_time_eq(s.as_bytes(), bearer.as_bytes()))
    {
        return Err(401);
    }
    if values.contains_key("transfer-encoding")
        || values.contains_key("content-encoding")
        || values.contains_key("upgrade")
    {
        return Err(400);
    }
    if !values.get("content-type").is_some_and(|s| {
        s.split(';')
            .next()
            .is_some_and(|s| s.trim().eq_ignore_ascii_case("application/json"))
    }) {
        return Err(415);
    }
    let length = values
        .get("content-length")
        .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit()))
        .ok_or(400u16)?
        .parse::<usize>()
        .map_err(|_| 413u16)?;
    if length == 0 || length > MAX_BYTES {
        return Err(413);
    }
    let expect = match values.get("expect") {
        None => false,
        Some(value) if value.eq_ignore_ascii_case("100-continue") => true,
        Some(_) => return Err(400),
    };
    Ok((signal, length, expect))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn busy_or_stopped_receiver_refuses_to_ingest() {
        let store = Mutex::new(TelemetryStore::default());
        let stop = AtomicBool::new(false);
        let body = br#"{"resourceLogs":[]}"#;
        let held = store.lock().unwrap();
        thread::scope(|scope| {
            let (tx, rx) = std::sync::mpsc::sync_channel(1);
            let (store, stop) = (&store, &stop);
            scope.spawn(move || {
                tx.send(ingest_request(store, stop, Signal::Logs, body))
                    .unwrap();
            });
            let while_held = rx.recv_timeout(Duration::from_secs(1));
            stop.store(true, Ordering::Release);
            drop(held);
            assert_eq!(while_held, Ok(503));
        });
        assert_eq!(ingest_request(&store, &stop, Signal::Logs, body), 503);
        stop.store(false, Ordering::Release);
        assert_eq!(ingest_request(&store, &stop, Signal::Logs, body), 200);
    }

    #[test]
    fn authenticated_bounded_signal_and_framing() {
        let header = "POST /v1/logs HTTP/1.1\r\nAuthorization: Bearer synthetic\r\nContent-Type: application/json\r\nContent-Length: 2";
        assert_eq!(
            parse_header(header, "Bearer synthetic"),
            Ok((Signal::Logs, 2, false))
        );
        assert_eq!(parse_header(header, "Bearer other"), Err(401));
        assert_eq!(
            parse_header(
                &format!("{header}\r\nTransfer-Encoding: chunked"),
                "Bearer synthetic"
            ),
            Err(400)
        );
        assert_eq!(
            parse_header(
                &format!("{header}\r\ncontent-length: 2"),
                "Bearer synthetic"
            ),
            Err(400)
        );
        assert_eq!(
            parse_header(
                &header.replace("Length: 2", "Length: 1048577"),
                "Bearer synthetic"
            ),
            Err(413)
        );
        assert_eq!(
            parse_header(
                &header.replace("/v1/logs", "/v1/traces"),
                "Bearer synthetic"
            ),
            Err(404)
        );
    }
}
