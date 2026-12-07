//! The device page: one self-contained HTML document embedded in the binary.

use std::sync::LazyLock;

const HTML: &str = include_str!("../assets/page.html");
const CSS: &str = include_str!("../assets/page.css");
const JS: &str = include_str!("../assets/page.js");

/// The page with its stylesheet and script inlined (no external resources).
pub fn html() -> &'static str {
    static PAGE: LazyLock<String> =
        LazyLock::new(|| HTML.replace("{{CSS}}", CSS).replace("{{JS}}", JS));
    &PAGE
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_is_self_contained() {
        let page = html();
        assert!(!page.contains("{{CSS}}") && !page.contains("{{JS}}"));
        for external in ["src=\"http", "href=\"http", "url(http", "@import", "<link"] {
            assert!(!page.contains(external), "external resource: {external}");
        }
        assert_eq!(page.matches("</script>").count(), 1);
        assert!(page.contains("prefers-color-scheme: dark"));
        assert!(page.contains("#f5f5f7") && page.contains("#0c0c0d"));
    }

    #[test]
    fn page_covers_the_protocol() {
        let page = html();
        for needle in [
            "'/ws/'",
            "t: 'touch'",
            "t: 'scroll'",
            "t: 'key'",
            "t: 'text'",
            "t: 'button'",
            "t: 'view'",
            "t: 'ping'",
            "embed",
            "设备未运行",
        ] {
            assert!(page.contains(needle), "missing {needle}");
        }
    }
}
