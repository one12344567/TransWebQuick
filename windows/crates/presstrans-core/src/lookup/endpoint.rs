use url::Url;

pub struct ServiceEndpoint;

impl ServiceEndpoint {
    /// Only explicit HTTPS services or loopback development servers; no credentials/query in URLs.
    pub fn completion_url(input: &str) -> Option<Url> {
        let value = input.trim();
        let mut url = Url::parse(value).ok()?;
        let host = url.host_str()?;
        if host.is_empty()
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return None;
        }
        let is_loopback = matches!(host, "localhost" | "127.0.0.1" | "[::1]" | "::1");
        if !(url.scheme() == "https" || (url.scheme() == "http" && is_loopback)) {
            return None;
        }
        let mut path = url.path().trim_end_matches('/').to_string();
        if !path.ends_with("/chat/completions") {
            path.push_str("/chat/completions");
        }
        url.set_path(&path);
        Some(url)
    }
}
