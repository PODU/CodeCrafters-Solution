mod api_versions;
mod broker;
mod cluster_metadata;
mod describe_topic_partitions;
mod fetch;
mod produce;
mod record_batches;
mod wire;

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::Result;

use broker::Broker;

const PORT: u16 = 9092;
const DEFAULT_LOG_DIRECTORY: &str = "/tmp/kraft-combined-logs";

fn main() -> Result<()> {
    let log_directory = match std::env::args().nth(1) {
        Some(properties) => log_directory_from(Path::new(&properties))?,
        None => PathBuf::from(DEFAULT_LOG_DIRECTORY),
    };
    Broker::new(PORT, log_directory).run()
}

/// Takes log.dirs from server.properties, the same place a real broker looks.
fn log_directory_from(properties_file: &Path) -> Result<PathBuf> {
    let properties = if properties_file.is_file() {
        fs::read_to_string(properties_file)?
    } else {
        String::new()
    };
    let dirs = properties
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#') && !line.starts_with('!'))
        .filter_map(|line| line.split_once(['=', ':']))
        .find(|(key, _)| key.trim() == "log.dirs")
        .map_or(DEFAULT_LOG_DIRECTORY, |(_, value)| value);
    // log.dirs can list several directories. We only ever use the first.
    Ok(PathBuf::from(dirs.split(',').next().unwrap_or_default().trim()))
}
