//! Command line: `sims-bridge serve --port <n> --token <t> [--adb <path>] [--axe <path>]`.

use std::path::PathBuf;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Config {
    pub port: u16,
    pub token: String,
    pub adb: Option<PathBuf>,
    pub axe: Option<PathBuf>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Command {
    Serve(Config),
    Version,
}

const USAGE: &str =
    "用法: sims-bridge serve --port <端口,0=任意> --token <令牌> [--adb <路径>] [--axe <路径>]";

fn valid_token(t: &str) -> bool {
    !t.is_empty()
        && t.len() <= 128
        && t.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

pub fn parse<I: IntoIterator<Item = String>>(args: I) -> Result<Command, String> {
    let mut it = args.into_iter();
    match it.next().as_deref() {
        Some("--version") | Some("-V") | Some("version") => return Ok(Command::Version),
        Some("serve") => {}
        _ => return Err(USAGE.to_string()),
    }
    let mut port = 0u16;
    let mut token = None;
    let mut adb = None;
    let mut axe = None;
    while let Some(flag) = it.next() {
        let mut value = |name: &str| it.next().ok_or_else(|| format!("{name} 缺少参数\n{USAGE}"));
        match flag.as_str() {
            "--port" => {
                let v = value("--port")?;
                port = v.parse().map_err(|_| format!("无效端口: {v}"))?;
            }
            "--token" => token = Some(value("--token")?),
            "--adb" => adb = Some(PathBuf::from(value("--adb")?)),
            "--axe" => axe = Some(PathBuf::from(value("--axe")?)),
            other => return Err(format!("未知参数: {other}\n{USAGE}")),
        }
    }
    let token = token.ok_or_else(|| format!("缺少 --token\n{USAGE}"))?;
    if !valid_token(&token) {
        return Err("--token 只能包含字母、数字、- 和 _".to_string());
    }
    Ok(Command::Serve(Config {
        port,
        token,
        adb,
        axe,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn parses_serve() {
        let c = parse(args(
            "serve --port 5000 --token abc123 --adb /x/adb --axe /y/axe",
        ))
        .unwrap();
        assert_eq!(
            c,
            Command::Serve(Config {
                port: 5000,
                token: "abc123".into(),
                adb: Some("/x/adb".into()),
                axe: Some("/y/axe".into()),
            })
        );
        let Command::Serve(c) = parse(args("serve --token T")).unwrap() else {
            panic!("not serve")
        };
        assert_eq!(c.port, 0);
        assert!(c.adb.is_none());
    }

    #[test]
    fn rejects_bad_input() {
        assert!(parse(args("")).is_err());
        assert!(parse(args("serve")).is_err());
        assert!(parse(args("serve --token")).is_err());
        assert!(parse(args("serve --token a/b")).is_err());
        assert!(parse(args("serve --token a --port x")).is_err());
        assert!(parse(args("serve --token a --port 70000")).is_err());
        assert!(parse(args("serve --token a --bogus 1")).is_err());
        assert_eq!(parse(args("--version")).unwrap(), Command::Version);
    }
}
