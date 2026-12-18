use crate::{http, music};
use std::{
    io::{self, Write},
    net::TcpStream,
    sync::{Condvar, Mutex},
    time::Duration,
};

#[derive(Default)]
pub struct Events {
    state: Mutex<State>,
    wake: Condvar,
}

#[derive(Default)]
struct State {
    clients: Vec<TcpStream>,
    pending: bool,
}

impl Events {
    pub fn subscribe(&self, mut stream: TcpStream) -> io::Result<u16> {
        let mut state = self.state.lock().unwrap();
        if state.clients.len() >= 16 {
            drop(state);
            http::send(stream, 503, "text/plain", b"stream unavailable\n")?;
            return Ok(503);
        }
        stream.set_nonblocking(true)?;
        stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache, no-store\r\nX-Accel-Buffering: no\r\nConnection: close\r\n\r\n: connected\n\n")?;
        state.clients.push(stream);
        state.pending = true;
        self.wake.notify_one();
        Ok(200)
    }

    pub fn refresh(&self) {
        let mut state = self.state.lock().unwrap();
        if !state.clients.is_empty() {
            state.pending = true;
            self.wake.notify_one();
        }
    }

    // One snapshot per interval for all browsers. Keep the lock free while
    // querying Music so new subscriptions and refreshes can arrive meanwhile.
    pub fn poll(&self, mut snapshot: impl FnMut() -> Vec<u8>) {
        let mut state = self.state.lock().unwrap();
        loop {
            while state.clients.is_empty() {
                state = self.wake.wait(state).unwrap();
            }
            state.pending = false;
            drop(state);
            self.publish(&snapshot());
            state = self.state.lock().unwrap();
            if !state.clients.is_empty() {
                (state, _) = self
                    .wake
                    .wait_timeout_while(state, Duration::from_secs(2), |s| !s.pending)
                    .unwrap();
            }
        }
    }
    pub fn publish(&self, raw: &[u8]) {
        let data =
            music::object(raw).unwrap_or_else(|| serde_json::json!({"error":"Music unavailable"}));
        let frame = format!("data: {data}\n\n");
        let mut state = self.state.lock().unwrap();
        // Drop slow readers instead of retaining an unbounded queue.
        state
            .clients
            .retain_mut(|s| s.write_all(frame.as_bytes()).is_ok());
    }
}
