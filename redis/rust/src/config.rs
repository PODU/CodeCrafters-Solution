//! Startup settings. Anything passed as `--name value` lands here and can be
//! read back with CONFIG GET.

use std::collections::HashMap;

pub struct Config {
    values: HashMap<String, String>,
}

impl Config {
    pub fn from_args(args: &[String]) -> Config {
        let dir = std::env::current_dir()
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_else(|_| ".".to_string());
        let mut values = HashMap::new();
        for (name, value) in [
            ("port", "6379".to_string()),
            ("dir", dir),
            ("dbfilename", "dump.rdb".to_string()),
            ("appendonly", "no".to_string()),
            ("appenddirname", "appendonlydir".to_string()),
            ("appendfilename", "appendonly.aof".to_string()),
            ("appendfsync", "everysec".to_string()),
        ] {
            values.insert(name.to_string(), value);
        }

        let mut i = 0;
        while i + 1 < args.len() {
            if let Some(name) = args[i].strip_prefix("--") {
                values.insert(name.to_lowercase(), args[i + 1].clone());
            }
            i += 2;
        }
        Config { values }
    }

    /// `None` for settings we've never heard of.
    pub fn get(&self, name: &str) -> Option<&str> {
        self.values.get(&name.to_lowercase()).map(|v| v.as_str())
    }

    /// A setting that always has a default.
    pub fn value(&self, name: &str) -> String {
        self.get(name).unwrap_or("").to_string()
    }

    pub fn port(&self) -> u16 {
        self.value("port").trim().parse().expect("--port must be a number")
    }

    pub fn append_only(&self) -> bool {
        self.value("appendonly").eq_ignore_ascii_case("yes")
    }

    /// "host port" when we're a replica.
    pub fn replica_of(&self) -> Option<&str> {
        self.get("replicaof")
    }
}
