use super::*;
use std::io::{BufRead, BufReader, Read, Write};

fn server() -> Server {
    let config = Config {
        bind: std::net::Ipv4Addr::LOCALHOST,
        port: 8888,
        token: Some("Secret".into()),
    };
    Server::new(config, "test-host".into(), |action, value| {
        if action == "artwork" {
            return Ok(b"42\n\nGIF89a000000".to_vec());
        }
        Ok(json!({"action":action,"value":value})
            .to_string()
            .into_bytes())
    })
}

fn connect(server: &Server, request: &str) -> BufReader<TcpStream> {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
    client
        .set_read_timeout(Some(Duration::from_secs(2)))
        .unwrap();
    client.write_all(request.as_bytes()).unwrap();
    server.handle(listener.accept().unwrap().0).unwrap();
    BufReader::new(client)
}
fn request(server: &Server, path: &str) -> String {
    let mut response = String::new();
    connect(
        server,
        &format!("POST {path} HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n"),
    )
    .read_to_string(&mut response)
    .unwrap();
    response
}

#[test]
fn dispatches_commands_with_correct_arguments() {
    let server = server();
    for &path in http::ENDPOINTS {
        let (query, value) = match path {
            "/seek" => ("?position=42", 42),
            "/volume/set" => ("?amount=0", 0),
            "/volume/up" => ("?amount=17", 17),
            "/volume/down" => ("", 5),
            "/events" | "/artwork" => continue,
            _ => ("", 0),
        };
        let response = request(&server, &format!("{path}{query}"));
        assert!(response.starts_with("HTTP/1.1 200 OK"));
        let body: Value = serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap();
        assert_eq!(body["action"], &path[1..]);
        assert_eq!(body["value"], value);
        if path == "/info" {
            assert_eq!(body["server"]["endpoints"], json!(http::ENDPOINTS));
            assert_eq!(body["server"]["bind"], "127.0.0.1");
            assert!(!response.contains("Secret"));
        }
    }
    assert!(request(&server, "/artwork?id=42").ends_with("GIF89a000000"));
    assert!(request(&server, "/artwork?id=41").starts_with("HTTP/1.1 404"));
    assert!(request(&server, "/no-such-command").starts_with("HTTP/1.1 404"));
}

#[test]
fn public_page_and_bearer_challenge() {
    let server = server();
    let mut page = Vec::new();
    connect(&server, "GET / HTTP/1.1\r\n\r\n")
        .read_to_end(&mut page)
        .unwrap();
    assert!(page.ends_with(include_bytes!("../index.html")));
    let mut denied = String::new();
    connect(&server, "GET /now HTTP/1.1\r\n\r\n")
        .read_to_string(&mut denied)
        .unwrap();
    assert!(denied.starts_with("HTTP/1.1 401 Unauthorized"));
    assert!(denied.contains("WWW-Authenticate: Bearer\r\n"));
    assert!(!denied.contains("Secret"));
}

#[test]
fn script_errors_preserve_info_and_return_json() {
    let mut server = server();
    server.query = |_, _| Err(io::Error::other("unavailable"));
    for path in ["/info", "/mute", "/now"] {
        let response = request(&server, path);
        assert!(response.starts_with("HTTP/1.1 500"));
        let body: Value = serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap();
        if path == "/info" {
            assert_eq!(body["music"]["running"], false);
            assert_eq!(body["server"]["hostname"], "test-host");
        } else {
            assert!(body["error"].is_string());
        }
    }
    assert!(request(&server, "/artwork").starts_with("HTTP/1.1 404"));
}

#[test]
fn shared_streams_receive_snapshots_and_enforce_capacity() {
    let server = server();
    let mut streams = Vec::new();
    for _ in 0..16 {
        let mut reader = connect(
            &server,
            "GET /events HTTP/1.1\r\nAuthorization: Bearer Secret\r\n\r\n",
        );
        let mut lines = reader.by_ref().lines().map(Result::unwrap);
        assert_eq!(lines.next().unwrap(), "HTTP/1.1 200 OK");
        assert!(
            lines
                .by_ref()
                .take_while(|l| !l.is_empty())
                .any(|l| l.contains("text/event-stream"))
        );
        assert!(lines.any(|l| l == ": connected"));
        assert_eq!(lines.next().unwrap(), "");
        streams.push(reader);
    }
    assert!(request(&server, "/events").starts_with("HTTP/1.1 503"));
    server.events.publish(b"{\"state\":\"paused\"}\n");
    for mut reader in streams {
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        assert_eq!(line, "data: {\"state\":\"paused\"}\n");
    }
}
