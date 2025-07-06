mod clone;
mod commit;
mod index;
mod objects;
mod pack;
mod pkt_line;
mod tree;

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process;

use anyhow::{Context, Result, bail};

use objects::{GitObject, Repository};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        eprintln!("usage: ./your_program.sh <command> [<args>]");
        process::exit(1);
    }
    if let Err(error) = run(&args) {
        eprintln!("fatal: {error:#}");
        process::exit(128); // what git itself exits with on fatal errors
    }
}

fn run(args: &[String]) -> Result<()> {
    let work_tree = std::env::current_dir()?;
    let repository = Repository::new(work_tree.clone());
    match args[0].as_str() {
        "init" => {
            repository.init("main")?;
            println!("Initialized git directory");
        }
        "cat-file" => cat_file(&repository, arg(args, 1)?, arg(args, 2)?)?,
        "hash-object" => hash_object(&repository, args)?,
        "ls-tree" => ls_tree(&repository, args)?,
        "write-tree" => match tree::write_tree(&repository, &work_tree)? {
            Some(hash) => println!("{hash}"),
            // An empty directory still has a hash: the empty tree's.
            None => println!("{}", repository.write("tree", &[])?),
        },
        "commit-tree" => commit_tree(&repository, args)?,
        "clone" => {
            let url = arg(args, 1)?;
            let dir = args.get(2).cloned().unwrap_or_else(|| default_directory_for(url));
            let target: PathBuf = work_tree.join(dir);
            std::fs::create_dir_all(&target)
                .with_context(|| format!("couldn't create {}", target.display()))?;
            clone::Remote::new(url).clone_into_directory(&target)?;
        }
        other => {
            eprintln!("Unknown command: {other}");
            process::exit(1);
        }
    }
    Ok(())
}

fn arg(args: &[String], index: usize) -> Result<&str> {
    match args.get(index) {
        Some(value) => Ok(value.as_str()),
        None => bail!("missing argument for {}", args[0]),
    }
}

fn cat_file(repository: &Repository, flag: &str, hash: &str) -> Result<()> {
    let object = repository.read(hash)?;
    match flag {
        "-t" => println!("{}", object.kind),
        "-s" => println!("{}", object.content.len()),
        "-p" => {
            if object.kind == "tree" {
                print_tree(&object, false)?;
            } else {
                // No newline of our own: blob contents come out exactly as stored.
                let mut out = std::io::stdout().lock();
                out.write_all(&object.content)?;
                out.flush()?;
            }
        }
        other => bail!("unknown cat-file option {other}"),
    }
    Ok(())
}

fn hash_object(repository: &Repository, args: &[String]) -> Result<()> {
    let write = arg(args, 1)? == "-w";
    let file = Path::new(&args[args.len() - 1]);
    let content = std::fs::read(file).with_context(|| format!("couldn't read {}", file.display()))?;
    let hash = if write {
        repository.write("blob", &content)?
    } else {
        objects::hash("blob", &content)
    };
    println!("{hash}");
    Ok(())
}

fn ls_tree(repository: &Repository, args: &[String]) -> Result<()> {
    let names_only = arg(args, 1)? == "--name-only";
    let tree = repository.read(&args[args.len() - 1])?;
    if tree.kind != "tree" {
        bail!("not a tree object");
    }
    print_tree(&tree, names_only)
}

fn print_tree(tree: &GitObject, names_only: bool) -> Result<()> {
    let mut out = std::io::stdout().lock();
    for entry in tree::parse(&tree.content)? {
        if names_only {
            writeln!(out, "{}", entry.name)?;
        } else {
            // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
            let kind = if entry.is_tree() {
                "tree"
            } else if entry.mode == tree::SUBMODULE {
                "commit"
            } else {
                "blob"
            };
            writeln!(out, "{:0>6} {} {}\t{}", entry.mode, kind, entry.hash, entry.name)?;
        }
    }
    out.flush()?;
    Ok(())
}

/// commit-tree <tree> [-p <parent>]... -m <message>
fn commit_tree(repository: &Repository, args: &[String]) -> Result<()> {
    let tree = arg(args, 1)?;
    let mut parents = Vec::new();
    let mut message = String::new();
    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "-p" => {
                parents.push(arg(args, i + 1)?.to_string());
                i += 1;
            }
            "-m" => {
                // Several -m flags become separate paragraphs, the way git does it.
                if !message.is_empty() {
                    message.push_str("\n\n");
                }
                message.push_str(arg(args, i + 1)?);
                i += 1;
            }
            _ => {}
        }
        i += 1;
    }
    println!("{}", commit::commit(repository, tree, &parents, &message)?);
    Ok(())
}

/// Like git: https://github.com/user/project.git clones into "project".
fn default_directory_for(url: &str) -> String {
    let trimmed = url.trim_end_matches('/');
    let name = trimmed.rsplit('/').next().unwrap_or(trimmed);
    name.strip_suffix(".git").unwrap_or(name).to_string()
}
