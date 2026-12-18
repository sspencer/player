use std::{env, fs, io, net::Ipv4Addr, path::PathBuf};

pub const USAGE: &str =
    "Usage: player [-p PORT | --port PORT | PORT] [-b IP | --bind IP] [-t TOKEN | --token TOKEN]
       player [--help | --version]
Long options accept --name=value. Use --token=VALUE for a leading dash.
Options override PLAYER_PORT, PLAYER_BIND and PLAYER_TOKEN, then ~/.config/player/config.ini.
Defaults to 0.0.0.0:8888 with authentication off.";

pub struct Config {
    pub bind: Ipv4Addr,
    pub port: u16,
    pub token: Option<String>,
}

#[derive(Default)]
struct Options {
    bind: Option<String>,
    port: Option<String>,
    token: Option<String>,
}

impl Options {
    fn parse(mut args: impl Iterator<Item = String>) -> Result<Option<Self>, String> {
        let mut opts = Self::default();
        while let Some(arg) = args.next() {
            let (name, inline) = match arg.split_once('=') {
                Some((key, v)) if key.starts_with("--") => (key, Some(v.to_owned())),
                _ => (arg.as_str(), None),
            };
            let dest = match name {
                "-h" | "--help" if inline.is_none() => {
                    println!("{USAGE}");
                    return Ok(None);
                }
                "--version" if inline.is_none() => {
                    println!("player {}", env!("CARGO_PKG_VERSION"));
                    return Ok(None);
                }
                "-b" | "--bind" => &mut opts.bind,
                "-p" | "--port" => &mut opts.port,
                "-t" | "--token" => &mut opts.token,
                _ if !arg.starts_with('-') && opts.port.is_none() => {
                    opts.port = Some(arg);
                    continue;
                }
                _ => return Err("unexpected argument".into()),
            };
            *dest = Some(
                inline
                    .or_else(|| args.next().filter(|v| !v.starts_with('-')))
                    .ok_or_else(|| format!("{name} requires a value"))?,
            );
        }
        Ok(Some(opts))
    }

    fn environment(
        &mut self,
        get: impl Fn(&str) -> Result<Option<String>, String>,
    ) -> Result<(), String> {
        if self.bind.is_none() {
            self.bind = get("PLAYER_BIND")?;
        }
        if self.port.is_none() {
            self.port = get("PLAYER_PORT")?.filter(|v| !v.is_empty());
        }
        if self.token.is_none() {
            self.token = get("PLAYER_TOKEN")?;
        }
        Ok(())
    }

    fn complete(&self) -> bool {
        self.bind.is_some() && self.port.is_some() && self.token.is_some()
    }

    fn file(&mut self, contents: &str) -> Result<(), String> {
        for line in contents.lines() {
            if self.complete() {
                break;
            }
            if line.contains('\0') {
                return Err("invalid config file".into());
            }
            let line = line.trim();
            let end = line.find([' ', '\t', '=', ':']).unwrap_or(line.len());
            let key = line[..end].to_ascii_lowercase();
            let dest = match key.as_str() {
                "token" => &mut self.token,
                "port" => &mut self.port,
                "bind" => &mut self.bind,
                _ => continue,
            };
            if dest.is_some() {
                continue;
            }
            let mut value = line[end..]
                .trim_start()
                .strip_prefix('=')
                .ok_or_else(|| format!("expected {key} = VALUE"))?;
            // Reject embedded comment markers instead of shortening a secret.
            if let Some(i) = value.find(['#', ';'])
                && (key != "token" || i == 0 || value[..i].ends_with(char::is_whitespace))
            {
                value = &value[..i];
            }
            *dest = Some(value.trim().to_owned());
        }
        Ok(())
    }

    fn resolve(self) -> Result<Config, String> {
        let port = self.port.as_deref().unwrap_or("8888");
        let port = port
            .parse::<u16>()
            .ok()
            .filter(|&n| n > 0 && port.bytes().all(|b| b.is_ascii_digit()))
            .ok_or("invalid port (expected 1-65535)")?;
        let bind = self
            .bind
            .as_deref()
            .unwrap_or("0.0.0.0")
            .parse()
            .map_err(|_| "invalid IPv4 bind address")?;
        if let Some(token) = &self.token {
            let base = token.trim_end_matches('=');
            if base.is_empty()
                || token.len() > 1024
                || !base
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"-._~+/".contains(&b))
            {
                return Err("invalid bearer token".into());
            }
        }
        Ok(Config {
            bind,
            port,
            token: self.token,
        })
    }
}

pub fn load() -> Result<Option<Config>, String> {
    let Some(mut opts) = Options::parse(env::args().skip(1))? else {
        return Ok(None);
    };
    opts.environment(|key| {
        env::var_os(key)
            .map(|s| s.into_string().map_err(|_| format!("invalid {key}")))
            .transpose()
    })?;
    if !opts.complete()
        && let Some(home) = env::var_os("HOME").filter(|s| !s.is_empty())
    {
        let path = PathBuf::from(home).join(".config/player/config.ini");
        match fs::read_to_string(&path) {
            Ok(data) => opts.file(&data)?,
            Err(e) if e.kind() == io::ErrorKind::NotFound => {}
            Err(e) => return Err(format!("{}: {e}", path.display())),
        }
    }
    opts.resolve().map(Some)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn args(a: &[&str]) -> Options {
        Options::parse(a.iter().map(|v| v.to_string()))
            .unwrap()
            .unwrap()
    }
    #[test]
    fn precedence() {
        let mut opts = args(&["-p", "9300"]);
        opts.environment(|k| {
            Ok(match k {
                "PLAYER_TOKEN" => Some("EnvKey".into()),
                "PLAYER_PORT" => Some("9000".into()),
                _ => None,
            })
        })
        .unwrap();
        opts.file("[server]\nport=bad\ntoken: bad\nBind = 127.0.0.1 ; local")
            .unwrap();
        let c = opts.resolve().unwrap();
        assert_eq!(c.port, 9300);
        assert_eq!(c.bind, Ipv4Addr::LOCALHOST);
        assert_eq!(c.token.as_deref(), Some("EnvKey"));
        let c = args(&["9500", "--token=-Key==", "--bind=127.0.0.1"])
            .resolve()
            .unwrap();
        assert_eq!(c.port, 9500);
        assert_eq!(c.token.as_deref(), Some("-Key=="));
        let mut opts = args(&[]);
        opts.environment(|k| Ok((k == "PLAYER_PORT").then(String::new)))
            .unwrap();
        opts.file("Token = File-Key== # test\nport=9123").unwrap();
        let c = opts.resolve().unwrap();
        assert_eq!(c.token.as_deref(), Some("File-Key=="));
        assert_eq!(c.port, 9123);
        assert_eq!(args(&[]).resolve().unwrap().port, 8888);
    }
    #[test]
    fn invalid_settings() {
        for v in ["", "0", "65536", "+1", "-1", "1_2"] {
            assert!(args(&[&format!("--port={v}")]).resolve().is_err());
        }
        for v in ["", "=", "a=b", "two words", "abc#def", &"x".repeat(1025)] {
            let mut opts = args(&[]);
            opts.file(&format!("token={v}")).unwrap();
            assert!(opts.resolve().is_err());
        }
        assert!(args(&["-b", "300.0.0.1"]).resolve().is_err());
        assert!(args(&[]).file("token: bad").is_err());
        assert!(Options::parse(["-t".to_string()].into_iter()).is_err());
    }
}
