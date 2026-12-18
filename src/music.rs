use serde_json::Value;
use std::{
    io::{self, Read},
    process::{Command, Stdio},
};

pub fn volume(action: &str) -> bool {
    action == "mute" || action.starts_with("volume")
}

pub fn run(action: &str, value: u32) -> io::Result<Vec<u8>> {
    let (language, script) = match action {
        "artwork" => ("JavaScript", include_str!("../scripts/artwork.js")),
        s if volume(s) => ("AppleScript", include_str!("../scripts/volume.applescript")),
        _ => ("JavaScript", include_str!("../scripts/music.js")),
    };
    let limit = if action == "artwork" {
        12 * 1024 * 1024
    } else {
        256 * 1024
    };
    let mut child = Command::new("/usr/bin/osascript")
        .env_remove("PLAYER_TOKEN")
        .args([
            "-l",
            language,
            "-e",
            script,
            "--",
            action,
            &value.to_string(),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut bytes = Vec::new();
    let read = child
        .stdout
        .take()
        .unwrap()
        .take(limit + 1)
        .read_to_end(&mut bytes);
    if !child.wait()?.success() || read? as u64 > limit {
        return Err(io::Error::other("automation failed"));
    }
    Ok(bytes)
}

pub fn object(output: &[u8]) -> Option<Value> {
    serde_json::from_slice::<Value>(output)
        .ok()
        .filter(Value::is_object)
}

fn image_type(data: &[u8]) -> Option<&'static str> {
    if data.len() < 12 {
        return None;
    }
    match data {
        [0xff, 0xd8, 0xff, ..] => Some("image/jpeg"),
        b if b.starts_with(b"\x89PNG\r\n\x1a\n") => Some("image/png"),
        b if b.starts_with(b"GIF8") => Some("image/gif"),
        b if b.starts_with(b"RIFF") && &b[8..12] == b"WEBP" => Some("image/webp"),
        _ => None,
    }
}

fn fingerprint(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf29ce484222325, |hash, &b| {
        (hash ^ u64::from(b)).wrapping_mul(0x100000001b3)
    })
}

#[derive(Default)]
pub struct Covers {
    last: Option<(u64, u64)>,
}
impl Covers {
    pub fn accept<'a>(
        &mut self,
        raw: &'a [u8],
        query: Option<&str>,
    ) -> Option<(&'static str, &'a [u8])> {
        let mut parts = raw.splitn(3, |&b| b == b'\n');
        let (id, album, data) = (parts.next()?, parts.next()?, parts.next()?);
        if let Some(q) = query
            && q.strip_prefix("id=")?.as_bytes() != id
        {
            return None;
        }
        let mime = image_type(data)?;
        // Empty album means Now Playing already matched the song. Library
        // artwork sometimes stays on the old album after a track change.
        if !album.is_empty() {
            let next = (fingerprint(data), fingerprint(album));
            if self
                .last
                .is_some_and(|old| old.0 == next.0 && old.1 != next.1)
            {
                return None;
            }
            self.last = Some(next);
        }
        Some((mime, data))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rejects_stale_library_images_but_accepts_matched_streams() {
        let mut covers = Covers::default();
        let a = b"1\na\nGIF89a123456\x00\n";
        assert!(covers.accept(a, Some("id=2")).is_none());
        assert_eq!(covers.accept(a, Some("id=1")).unwrap().1, &a[4..]);
        assert!(covers.accept(a, None).is_some());
        for _ in 0..2 {
            assert!(covers.accept(b"2\nb\nGIF89a123456\x00\n", None).is_none());
        }
        assert!(covers.accept(b"2\n\nGIF89a123456\x00\n", None).is_some());
        assert_eq!(
            covers.accept(b"2\nb\nRIFF0000WEBP", None).unwrap().0,
            "image/webp"
        );
        assert!(covers.accept(b"2\nb\n<html></html>", None).is_none());
        assert_eq!(image_type(b"\xff\xd8\xff123456789"), Some("image/jpeg"));
        assert_eq!(image_type(b"\x89PNG\r\n\x1a\n1234"), Some("image/png"));
    }
}
