use std::io::{self, Read, Write};
use subtle::ConstantTimeEq;

pub const ENDPOINTS: &[&str] = &[
    "/info",
    "/now",
    "/events",
    "/artwork",
    "/play",
    "/pause",
    "/resume",
    "/toggle",
    "/next",
    "/previous",
    "/seek",
    "/shuffle",
    "/repeat",
    "/volume",
    "/volume/up",
    "/volume/down",
    "/volume/set",
    "/mute",
];

pub const BAD: Error = Error(400, "bad request");
const DENIED: Error = Error(401, "unauthorized");

#[derive(Debug, PartialEq, Eq)]
pub struct Error(pub u16, pub &'static str);

pub struct Request<'a> {
    pub method: &'a str,
    pub path: &'a str,
    pub query: Option<&'a str>,
    pub value: u32,
}

fn bearer(value: &[u8], token: &str) -> bool {
    let Some((scheme, key)) = value.split_at_checked(7) else {
        return false;
    };
    scheme.eq_ignore_ascii_case(b"Bearer ") && bool::from(key.trim_ascii().ct_eq(token.as_bytes()))
}

fn number(s: &str, max_len: usize) -> Option<u32> {
    if s.len() > max_len || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

fn amount(query: &str, absolute: bool) -> Option<u32> {
    let mut value = None;
    for part in query.split('&') {
        if part == "amount" {
            return None;
        }
        if let Some(s) = part.strip_prefix("amount=") {
            let n = number(s, 3)?;
            if value.is_some() || n > 100 || (!absolute && n == 0) {
                return None;
            }
            value = Some(n);
        }
    }
    value.or_else(|| (!absolute).then_some(5))
}

pub fn parse<'a>(raw: &'a [u8], token: Option<&str>) -> Result<Request<'a>, Error> {
    let mut headers = [httparse::EMPTY_HEADER; 128];
    let mut head = httparse::Request::new(&mut headers);
    if !head.parse(raw).map_err(|_| BAD)?.is_complete() {
        return Err(BAD);
    }
    let method = head.method.ok_or(BAD)?;
    let target = head.path.ok_or(BAD)?;
    if target.len() > 255 || !target.is_ascii() {
        return Err(BAD);
    }
    let public = method == "GET" && target == "/";
    let mut authorized = false;
    for header in head.headers.iter() {
        if header.name.eq_ignore_ascii_case("Authorization")
            && let Some(key) = token
        {
            if authorized || !bearer(header.value, key) {
                return Err(DENIED);
            }
            authorized = true;
        }
        if !public
            && header.name.eq_ignore_ascii_case("Sec-Fetch-Site")
            && !header.value.eq_ignore_ascii_case(b"same-origin")
            && !header.value.eq_ignore_ascii_case(b"none")
        {
            return Err(Error(403, "forbidden"));
        }
    }
    if !public && token.is_some() && !authorized {
        return Err(DENIED);
    }
    if !matches!(method, "GET" | "POST") {
        return Err(Error(405, "method not allowed"));
    }
    let (path, query) = target
        .split_once('?')
        .map_or((target, None), |(p, q)| (p, Some(q)));
    if !(ENDPOINTS.contains(&path) || method == "GET" && path == "/") {
        return Err(Error(404, "not found"));
    }
    let value = match path {
        "/seek" => query
            .and_then(|q| q.strip_prefix("position="))
            .and_then(|v| number(v, 8))
            .ok_or(Error(400, "invalid position"))?,
        "/volume/up" | "/volume/down" | "/volume/set" => {
            amount(query.unwrap_or_default(), path == "/volume/set")
                .ok_or(Error(400, "invalid volume amount"))?
        }
        _ => 0,
    };
    Ok(Request {
        method,
        path,
        query,
        value,
    })
}

// Stop at the first blank line, even if the body looks like more headers.
pub fn read_head(mut stream: impl Read, buf: &mut [u8]) -> io::Result<&[u8]> {
    let mut used: usize = 0;
    while used < buf.len() {
        let offset = used.saturating_sub(2);
        let n = stream.read(&mut buf[used..])?;
        used += n;
        let chunk = &buf[offset..used];
        if n == 0
            || chunk.windows(3).any(|w| w == b"\n\r\n")
            || chunk.windows(2).any(|w| w == b"\n\n")
        {
            break;
        }
    }
    Ok(&buf[..used])
}

pub fn send(mut stream: impl Write, status: u16, mime: &str, body: &[u8]) -> io::Result<()> {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    };
    let auth = if status == 401 {
        "WWW-Authenticate: Bearer\r\n"
    } else {
        ""
    };
    write!(
        stream,
        "HTTP/1.1 {status} {reason}\r\n{auth}Content-Type: {mime}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    stream.write_all(body)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn authentication() {
        let auth = "Authorization: Bearer Secret\r\n";
        for headers in [
            "",
            "Authorization: Bearer secret\r\n",
            "Authorization: Basic Secret\r\n",
            &format!("{auth}{auth}"),
            &format!("\r\n{auth}"),
            &format!("X-{auth}"),
        ] {
            let raw = format!("POST /play HTTP/1.1\r\n{headers}\r\n");
            assert_eq!(parse(raw.as_bytes(), Some("Secret")).err(), Some(DENIED));
        }
        assert!(parse(b"GET / HTTP/1.1\r\n\r\n", Some("Secret")).is_ok());
        assert!(
            parse(
                b"POST /play HTTP/1.1\r\nauthorization:\tbearer Secret \r\n\r\n",
                Some("Secret")
            )
            .is_ok()
        );
        for path in ENDPOINTS {
            let raw = format!("GET {path} HTTP/1.1\r\n\r\n");
            assert_eq!(parse(raw.as_bytes(), Some("Secret")).err(), Some(DENIED));
        }
    }
    #[test]
    fn browser_requests() {
        for site in ["same-site", "cross-site", "none", "same-origin"] {
            let raw = format!("GET /now HTTP/1.1\r\nSec-Fetch-Site: {site}\r\n\r\n");
            assert_eq!(
                parse(raw.as_bytes(), None).is_ok(),
                matches!(site, "none" | "same-origin")
            );
        }
        for raw in [
            "GET /\x1bplay HTTP/1.1\r\n\r\n",
            "GET /play HTTP/1.1\r\n",
            "GET /now HTTP/1.1\r\n folded\r\n\r\n",
            &format!("GET /{} HTTP/1.1\r\n\r\n", "a".repeat(260)),
        ] {
            assert_eq!(parse(raw.as_bytes(), None).err(), Some(BAD));
        }
    }
    #[test]
    fn seek_and_volume() {
        for path in [
            "/seek",
            "/seek?position=-1",
            "/seek?position=123456789",
            "/volume/set",
            "/volume/up?amount=0",
            "/volume/down?amount=101",
            "/volume/set?amount=1&amount=2",
            "/volume/set?amount",
            "/volume/up?amount=",
        ] {
            let raw = format!("GET {path} HTTP/1.1\r\n\r\n");
            assert_eq!(parse(raw.as_bytes(), None).err().unwrap().0, 400);
        }
        assert_eq!(amount("", false), Some(5));
        assert_eq!(amount("x=y&amount=100", false), Some(100));
        assert_eq!(amount("amount=0", true), Some(0));
    }
}
