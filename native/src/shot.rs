//! Screenshot file naming: `<device name> <YYYY-MM-DD HH.MM.SS>.png`, never overwriting.

use chrono::{Local, NaiveDateTime};
use std::path::{Path, PathBuf};

/// Replaces characters that are illegal or awkward in file names.
fn sanitize(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .map(|c| {
            if c.is_control() || matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') {
                '_'
            } else {
                c
            }
        })
        .collect();
    let cleaned = cleaned.trim().trim_matches('.').trim();
    if cleaned.is_empty() {
        "屏幕截图".to_string()
    } else {
        cleaned.to_string()
    }
}

pub fn file_name(name: &str, at: NaiveDateTime) -> String {
    format!("{} {}.png", sanitize(name), at.format("%Y-%m-%d %H.%M.%S"))
}

/// First free path for a screenshot of `name` taken now inside `dir`.
pub fn next_path(dir: &Path, name: &str) -> PathBuf {
    unique(dir, &file_name(name, Local::now().naive_local()), |p| {
        p.exists()
    })
}

fn unique(dir: &Path, file: &str, exists: impl Fn(&Path) -> bool) -> PathBuf {
    let first = dir.join(file);
    if !exists(&first) {
        return first;
    }
    let stem = file.strip_suffix(".png").unwrap_or(file);
    let mut n = 2u32;
    loop {
        let candidate = dir.join(format!("{stem} ({n}).png"));
        if !exists(&candidate) || n > 9999 {
            return candidate;
        }
        n += 1;
    }
}

/// `~/Desktop`, the default screenshot folder.
pub fn default_dir() -> PathBuf {
    match std::env::var_os("HOME") {
        Some(home) => PathBuf::from(home).join("Desktop"),
        None => std::env::temp_dir(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::NaiveDate;

    fn at() -> NaiveDateTime {
        NaiveDate::from_ymd_opt(2026, 12, 7)
            .unwrap()
            .and_hms_opt(16, 20, 11)
            .unwrap()
    }

    #[test]
    fn names_follow_the_contract() {
        assert_eq!(
            file_name("Pixel 8", at()),
            "Pixel 8 2026-12-07 16.20.11.png"
        );
        assert_eq!(file_name("a/b:c", at()), "a_b_c 2026-12-07 16.20.11.png");
        assert_eq!(file_name("  ", at()), "屏幕截图 2026-12-07 16.20.11.png");
        assert_eq!(file_name("..", at()), "屏幕截图 2026-12-07 16.20.11.png");
    }

    #[test]
    fn collisions_get_a_counter() {
        let dir = Path::new("/x");
        let taken = ["/x/a.png", "/x/a (2).png"];
        let p = unique(dir, "a.png", |p| taken.iter().any(|t| Path::new(t) == p));
        assert_eq!(p, Path::new("/x/a (3).png"));
        assert_eq!(unique(dir, "b.png", |_| false), Path::new("/x/b.png"));
    }
}
