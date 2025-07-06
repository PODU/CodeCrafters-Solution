//! git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
//!   1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
//!   2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
//! Then unpack the objects, write the refs, and check out the files.

use std::fs;
use std::path::Path;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use reqwest::blocking::Client;
use reqwest::header::{ACCEPT, CONTENT_TYPE};

use crate::objects::Repository;
use crate::{commit, index, pack, pkt_line, tree};

const USER_AGENT: &str = "git/2.0 (codecrafters-rust)";

/// The refs a server advertises, in the order it sent them.
struct Advertisement {
    refs: Vec<(String, String)>,
    default_branch: String,
}

impl Advertisement {
    fn get(&self, name: &str) -> Option<&str> {
        self.refs.iter().find(|(ref_name, _)| ref_name == name).map(|(_, hash)| hash.as_str())
    }
}

pub struct Remote {
    url: String,
    http: Client,
}

impl Remote {
    pub fn new(url: &str) -> Self {
        let http = Client::builder()
            .user_agent(USER_AGENT)
            .connect_timeout(Duration::from_secs(20))
            .timeout(Duration::from_secs(300))
            .build()
            .expect("the HTTP client can be built");
        Remote { url: url.trim_end_matches('/').to_string(), http }
    }

    pub fn clone_into_directory(&self, directory: &Path) -> Result<()> {
        let advertisement = self.discover_refs()?;
        if advertisement.refs.is_empty() {
            bail!("the remote repository is empty");
        }

        let repository = Repository::new(directory.to_path_buf());
        repository.init(&advertisement.default_branch)?;
        let mut wants: Vec<&str> = Vec::new();
        for (_, hash) in &advertisement.refs {
            if !wants.contains(&hash.as_str()) {
                wants.push(hash);
            }
        }
        let pack = self.fetch_pack(&wants)?;
        let count = pack::unpack_into(&pack, &repository)?;
        eprintln!("Unpacked {count} objects");

        // Branches become remote-tracking refs, as in a normal clone. The default
        // branch also gets a local branch, since it's the one we check out.
        for (name, hash) in &advertisement.refs {
            if let Some(branch) = name.strip_prefix("refs/heads/") {
                repository.write_ref(&format!("refs/remotes/origin/{branch}"), hash)?;
            } else if name.starts_with("refs/tags/") {
                repository.write_ref(name, hash)?;
            }
        }
        let branch = &advertisement.default_branch;
        let head = advertisement.get("HEAD").context("the remote has no HEAD")?;
        repository.write_ref(&format!("refs/heads/{branch}"), head)?;
        fs::write(
            repository.git_dir.join("config"),
            format!(
                "[core]\n\trepositoryformatversion = 0\n\tbare = false\n\
                 [remote \"origin\"]\n\turl = {}\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n\
                 [branch \"{branch}\"]\n\tremote = origin\n\tmerge = refs/heads/{branch}\n",
                self.url
            ),
        )?;

        let mut checked_out = Vec::new();
        let tree_hash = commit::tree_of(&repository, head)?;
        tree::checkout(&repository, &tree_hash, directory, "", &mut checked_out)?;
        index::write(&repository, checked_out)
    }

    fn discover_refs(&self) -> Result<Advertisement> {
        let response = self
            .http
            .get(format!("{}/info/refs?service=git-upload-pack", self.url))
            .send()
            .context("couldn't list refs")?;
        if response.status().as_u16() != 200 {
            bail!("couldn't list refs: HTTP {}", response.status().as_u16());
        }
        let body = response.bytes()?;

        // The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
        // server's capabilities after a NUL, including which branch HEAD points to.
        let mut refs: Vec<(String, String)> = Vec::new();
        let mut default_branch = "main".to_string();
        let mut lines = pkt_line::PktLines::new(&body);
        while lines.has_more() {
            let Some(line) = lines.next_line()? else {
                continue; // flush packets separate the service banner from the refs
            };
            let decoded = String::from_utf8_lossy(line);
            let mut text = decoded.trim_end();
            if text.starts_with('#') {
                continue;
            }
            if let Some(nul) = text.find('\0') {
                for capability in text[nul + 1..].split(' ') {
                    if let Some(branch) = capability.strip_prefix("symref=HEAD:refs/heads/") {
                        default_branch = branch.to_string();
                    }
                }
                text = &text[..nul];
            }
            if let Some((hash, name)) = text.split_once(' ') {
                if !name.ends_with("^{}") {
                    put(&mut refs, name, hash);
                }
            }
        }
        let default_ref = format!("refs/heads/{default_branch}");
        let has_head = refs.iter().any(|(name, _)| name == "HEAD");
        let default_hash = refs.iter().find(|(name, _)| *name == default_ref).map(|(_, hash)| hash.clone());
        if let (false, Some(hash)) = (has_head, default_hash) {
            put(&mut refs, "HEAD", &hash);
        }
        Ok(Advertisement { refs, default_branch })
    }

    /// Asks for the given commits and everything they reference. No side-band, so the pack follows the NAK as-is.
    fn fetch_pack(&self, wants: &[&str]) -> Result<Vec<u8>> {
        let mut request = Vec::new();
        for (i, want) in wants.iter().enumerate() {
            // ofs-delta lets the server use the smaller kind of delta. We can read both.
            let capabilities = if i == 0 { " ofs-delta" } else { "" };
            pkt_line::write(&mut request, &format!("want {want}{capabilities}\n"));
        }
        pkt_line::write_flush(&mut request);
        pkt_line::write(&mut request, "done\n");

        let response = self
            .http
            .post(format!("{}/git-upload-pack", self.url))
            .header(CONTENT_TYPE, "application/x-git-upload-pack-request")
            .header(ACCEPT, "application/x-git-upload-pack-result")
            .body(request)
            .send()
            .context("couldn't fetch objects")?;
        if response.status().as_u16() != 200 {
            bail!("couldn't fetch objects: HTTP {}", response.status().as_u16());
        }
        let body = response.bytes()?;

        // The server says NAK (we have no objects in common), and the raw pack follows.
        let mut lines = pkt_line::PktLines::new(&body);
        while lines.has_more() {
            if let Some(line) = lines.next_line()? {
                if line.starts_with(b"NAK") {
                    return Ok(lines.rest().to_vec());
                }
            }
        }
        bail!("the server's answer has no packfile in it")
    }
}

/// Like a map insert: replaces the value of an existing ref, keeping its place.
fn put(refs: &mut Vec<(String, String)>, name: &str, hash: &str) {
    match refs.iter_mut().find(|(ref_name, _)| ref_name == name) {
        Some(existing) => existing.1 = hash.to_string(),
        None => refs.push((name.to_string(), hash.to_string())),
    }
}
