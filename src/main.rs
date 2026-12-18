mod config;
mod events;
mod http;
mod music;

use config::Config;
use serde_json::{Value, json};
use std::{
    io,
    net::{TcpListener, TcpStream},
    process::{self, Command},
    sync::Mutex,
    thread,
    time::{Duration, Instant},
};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

fn timestamp() -> String {
    OffsetDateTime::now_utc()
        .replace_nanosecond(0)
        .unwrap()
        .format(&Rfc3339)
        .unwrap()
}

fn hostname() -> String {
    Command::new("/bin/hostname")
        .env_remove("PLAYER_TOKEN")
        .output()
        .ok()
        .filter(|p| p.status.success())
        .map(|p| String::from_utf8_lossy(&p.stdout).trim().to_owned())
        .unwrap_or_else(|| "unknown".into())
}

type Query = fn(&str, u32) -> io::Result<Vec<u8>>;

struct Server {
    config: Config,
    hostname: String,
    started_at: String,
    start: Instant,
    events: events::Events,
    covers: Mutex<music::Covers>,
    controls: Mutex<()>,
    query: Query,
}

impl Server {
    fn new(config: Config, hostname: String, query: Query) -> Self {
        Self {
            config,
            hostname,
            query,
            started_at: timestamp(),
            start: Instant::now(),
            events: Default::default(),
            covers: Default::default(),
            controls: Mutex::new(()),
        }
    }

    fn info(&self) -> Value {
        json!({
            "version":env!("CARGO_PKG_VERSION"),
            "port":self.config.port,"bind":self.config.bind,"pid":process::id(),
            "hostname":self.hostname,"started_at":self.started_at,
            "uptime_seconds":self.start.elapsed().as_secs(),"endpoints":http::ENDPOINTS,
        })
    }

    fn json(&self, action: &str, value: u32) -> (u16, Value) {
        // Serialize changes such as read-modify-write volume steps, without
        // making them wait for a separate artwork download.
        let changes = !matches!(action, "info" | "now" | "volume");
        let _guard = changes.then(|| self.controls.lock().unwrap());
        let result = (self.query)(action, value)
            .ok()
            .and_then(|bytes| music::object(&bytes));
        if changes {
            self.events.refresh();
        }
        let status = if result.is_some() { 200 } else { 500 };
        let mut body = result.unwrap_or_else(|| match action {
            "info" => {
                json!({"music":{"running":false,"error":"failed to query Music app"},"track":null})
            }
            s if music::volume(s) => json!({"error":"volume command failed"}),
            _ => json!({"error":"Music command failed","track":null}),
        });
        if action == "info" {
            body["server"] = self.info();
        }
        (status, body)
    }

    fn route(&self, stream: TcpStream, req: &http::Request) -> io::Result<u16> {
        match req.path {
            "/" => http::send(
                stream,
                200,
                "text/html; charset=utf-8",
                include_bytes!("../index.html"),
            )?,
            "/events" => return self.events.subscribe(stream),
            "/artwork" => {
                let mut covers = self.covers.lock().unwrap();
                let raw = (self.query)("artwork", 0).unwrap_or_default();
                let image = covers.accept(&raw, req.query);
                drop(covers);
                if let Some((mime, data)) = image {
                    http::send(stream, 200, mime, data)?;
                } else {
                    http::send(stream, 404, "text/plain", b"no artwork\n")?;
                    return Ok(404);
                }
            }
            path => {
                let (status, body) = self.json(&path[1..], req.value);
                http::send(
                    stream,
                    status,
                    "application/json",
                    format!("{body}\n").as_bytes(),
                )?;
                return Ok(status);
            }
        }
        Ok(200)
    }

    fn handle(&self, stream: TcpStream) -> io::Result<()> {
        let peer = stream.peer_addr()?.ip();
        let timeout = Some(Duration::from_secs(5));
        stream.set_read_timeout(timeout)?;
        stream.set_write_timeout(timeout)?;
        let mut buf = [0; 8192];
        let raw = http::read_head(&stream, &mut buf)?;
        if raw.is_empty() {
            return Ok(());
        }
        let (method, path, status) = match http::parse(raw, self.config.token.as_deref()) {
            Ok(req) => (req.method, req.path, self.route(stream, &req)?),
            Err(http::Error(status, message)) => {
                http::send(
                    stream,
                    status,
                    "text/plain",
                    format!("{message}\n").as_bytes(),
                )?;
                ("-", "-", status)
            }
        };
        println!("{} {peer} {method} {path} {status}", timestamp());
        Ok(())
    }

    fn serve(&self, listener: TcpListener) {
        thread::scope(|scope| {
            scope.spawn(|| {
                self.events
                    .poll(|| (self.query)("events", 0).unwrap_or_default())
            });
            // Fixed workers bound the number of outstanding requests. SSE
            // sockets transfer to the poller and don't occupy workers.
            for _ in 0..16 {
                scope.spawn(|| {
                    for client in listener.incoming() {
                        match client {
                            Ok(stream) => {
                                if let Err(e) = self.handle(stream) {
                                    eprintln!("request: {e}");
                                }
                            }
                            Err(e) => {
                                eprintln!("accept: {e}");
                                thread::sleep(Duration::from_millis(100));
                            }
                        }
                    }
                });
            }
        });
    }
}

fn main() -> io::Result<()> {
    let Some(config) = config::load().unwrap_or_else(|e| {
        eprintln!("error: {e}\n{}", config::USAGE);
        process::exit(1)
    }) else {
        return Ok(());
    };
    let listener = TcpListener::bind((config.bind, config.port))?;
    println!(
        "Listening on {} auth={}",
        listener.local_addr()?,
        if config.token.is_some() {
            "bearer"
        } else {
            "off"
        }
    );
    Server::new(config, hostname(), music::run).serve(listener);
    Ok(())
}

#[cfg(test)]
mod tests;
