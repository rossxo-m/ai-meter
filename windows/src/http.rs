//! Minimal HTTPS client: no cookies, caches or redirects (so credentials never reach another
//! host), bounded response sizes, and short timeouts. Uses the system TLS stack (SChannel).

use std::io::Read;
use std::sync::{Arc, OnceLock};
use std::time::Duration;

pub struct Response {
    pub status: u16,
    pub body: Vec<u8>,
}

#[derive(Debug)]
pub enum HttpError {
    /// DNS, connect, TLS or timeout failure.
    Network,
    /// The body exceeded the size limit or could not be read.
    Body,
}

const USER_AGENT: &str = concat!("AI-Meter-Windows/", env!("CARGO_PKG_VERSION"));

fn tls_connector(accept_self_signed: bool) -> Result<Arc<native_tls::TlsConnector>, HttpError> {
    static STANDARD: OnceLock<Arc<native_tls::TlsConnector>> = OnceLock::new();
    static LOOPBACK: OnceLock<Arc<native_tls::TlsConnector>> = OnceLock::new();
    let cell = if accept_self_signed { &LOOPBACK } else { &STANDARD };
    if let Some(tls) = cell.get() {
        return Ok(Arc::clone(tls));
    }
    let mut tls = native_tls::TlsConnector::builder();
    if accept_self_signed {
        // Only used for 127.0.0.1 (see `loopback_post`).
        tls.danger_accept_invalid_certs(true).danger_accept_invalid_hostnames(true);
    }
    let built = Arc::new(tls.build().map_err(|_| HttpError::Network)?);
    let _ = cell.set(Arc::clone(&built));
    Ok(built)
}

fn agent(timeout: Duration, accept_self_signed: bool) -> Result<ureq::Agent, HttpError> {
    let tls = tls_connector(accept_self_signed)?;
    Ok(ureq::AgentBuilder::new()
        .tls_connector(tls)
        .redirects(0)
        .timeout_connect(Duration::from_secs(8).min(timeout))
        .timeout(timeout)
        .user_agent(USER_AGENT)
        .build())
}

fn received(result: Result<ureq::Response, ureq::Error>) -> Result<ureq::Response, HttpError> {
    match result {
        Ok(response) | Err(ureq::Error::Status(_, response)) => Ok(response),
        Err(ureq::Error::Transport(_)) => Err(HttpError::Network),
    }
}

fn body(response: ureq::Response, limit: usize) -> Result<Vec<u8>, HttpError> {
    let hint = response
        .header("Content-Length")
        .and_then(|value| value.trim().parse::<usize>().ok())
        .map(|len| len.min(limit))
        .unwrap_or(0);
    let mut bytes = Vec::with_capacity(if hint > 0 { hint.saturating_add(1) } else { 0 });
    response.into_reader().take(limit as u64 + 1).read_to_end(&mut bytes).map_err(|_| HttpError::Body)?;
    if bytes.len() > limit { return Err(HttpError::Body); }
    Ok(bytes)
}

fn finish(result: Result<ureq::Response, ureq::Error>, limit: usize) -> Result<Response, HttpError> {
    let response = received(result)?;
    let status = response.status();
    Ok(Response { status, body: body(response, limit)? })
}

fn get_response(url: &str, headers: &[(&str, &str)]) -> Result<ureq::Response, HttpError> {
    let agent = agent(Duration::from_secs(20), false)?;
    let mut request = agent.get(url);
    for (name, value) in headers {
        request = request.set(name, value);
    }
    received(request.call())
}

pub fn get(url: &str, headers: &[(&str, &str)], limit: usize) -> Result<Response, HttpError> {
    let response = get_response(url, headers)?;
    let status = response.status();
    Ok(Response { status, body: body(response, limit)? })
}

#[derive(Debug)]
pub(crate) struct UsageResponse {
    pub status: u16,
    pub retry_after: Option<String>,
    pub server_date: Option<String>,
    pub body: Result<Vec<u8>, HttpError>,
}

/// Preserve status and Retry-After even when an error response's body is untrusted or oversized.
pub(crate) fn get_usage(url: &str, headers: &[(&str, &str)], limit: usize) -> Result<UsageResponse, HttpError> {
    let response = get_response(url, headers)?;
    let status = response.status();
    let retry_after = response.header("Retry-After").map(str::to_string);
    let server_date = response.header("Date").map(str::to_string);
    let body = if status == 200 { body(response, limit) } else { Ok(Vec::new()) };
    Ok(UsageResponse { status, retry_after, server_date, body })
}

pub fn post_json(url: &str, body: &serde_json::Value, headers: &[(&str, &str)], limit: usize) -> Result<Response, HttpError> {
    let agent = agent(Duration::from_secs(20), false)?;
    let mut request = agent.post(url).set("Content-Type", "application/json");
    for (name, value) in headers {
        request = request.set(name, value);
    }
    let bytes = serde_json::to_vec(body).map_err(|_| HttpError::Body)?;
    finish(request.send_bytes(&bytes), limit)
}

/// POST to a service on 127.0.0.1 that uses a self-signed certificate (Antigravity's language
/// server). Refuses any other host.
pub fn loopback_post(url: &str, body: &[u8], headers: &[(&str, &str)], limit: usize, timeout: Duration) -> Result<Response, HttpError> {
    let host_ok = url.starts_with("https://127.0.0.1:") || url.starts_with("http://127.0.0.1:");
    if !host_ok {
        return Err(HttpError::Network);
    }
    let agent = agent(timeout, url.starts_with("https://"))?;
    let mut request = agent.post(url).set("Content-Type", "application/json");
    for (name, value) in headers {
        request = request.set(name, value);
    }
    finish(request.send_bytes(body), limit)
}

/// GET with a bearer token on the tailnet (peer sync). Plain HTTP; the tailnet is encrypted.
pub fn peer_get(url: &str, token: &str, limit: usize) -> Result<Response, HttpError> {
    let agent = agent(Duration::from_secs(5), false)?;
    let auth = format!("Bearer {token}");
    finish(agent.get(url).set("Authorization", &auth).call(), limit)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpListener;

    #[test]
    fn usage_keeps_throttle_status_and_headers_without_reading_the_error_body() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0; 2048];
            let _ = stream.read(&mut request).unwrap();
            stream.write_all(b"HTTP/1.1 429 Too Many Requests\r\nRetry-After: 421\r\nDate: Wed, 05 Nov 2025 09:00:00 GMT\r\nContent-Length: 999999999\r\nConnection: close\r\n\r\nnot JSON").unwrap();
        });
        let response = get_usage(&format!("http://{address}/usage"), &[], 1).unwrap();
        server.join().unwrap();
        assert_eq!(response.status, 429);
        assert_eq!(response.retry_after.as_deref(), Some("421"));
        assert_eq!(response.server_date.as_deref(), Some("Wed, 05 Nov 2025 09:00:00 GMT"));
    }
}
