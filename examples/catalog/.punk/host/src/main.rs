//! The wiring: `punk-catalog <from> <to>` shows the files in the folder `<from>`, on ambit's
//! native terminal, and copies the marked ones into the folder `<to>`. The app itself reads
//! no files: this program does it, as the host commands `catalog.page` and `files.copy`.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use punk_catalog::{Commands, WithCommands};
use punk_tui::{Cancel, Job};

/// The files in a page of the catalog.
const PAGE: usize = 100;

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    let (Some(from), Some(to)) = (args.next(), args.next()) else {
        eprintln!("usage: punk-catalog <folder to list> <folder to copy to>");
        return ExitCode::from(2);
    };
    let files = Files {
        from: PathBuf::from(from),
        to: PathBuf::from(to),
    };
    let app = punk_catalog::init(ambit_caps_native::StdClock::new())
        .with_colors(colors())
        .with_commands(files);
    match ambit_tui_native::run(app, Default::default()) {
        Ok(_) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("punk-catalog: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The colours of this terminal: none (`NO_COLOR`), truecolor, 256 or 16 (`COLORTERM` and `TERM`).
fn colors() -> punk_tui::Colors {
    let no_color = std::env::var("NO_COLOR").ok();
    let colorterm = std::env::var("COLORTERM").ok();
    let term = std::env::var("TERM").ok();
    punk_tui::Colors::detect_env(no_color.as_deref(), colorterm.as_deref(), term.as_deref())
}

/// The host commands: the files of `from`, copied into `to`.
struct Files {
    from: PathBuf,
    to: PathBuf,
}

impl Commands for Files {
    /// `{"from": n}`: the plain files of the folder by name, from the `n`th on, a page at a
    /// time: `{"entries": [{"name", "size"}], "more": bool}`.
    ///
    /// For a small example this reads and sorts the whole folder for every page. A host for big
    /// folders would keep a cursor or a cached listing between pages instead.
    fn catalog_page(&self, arg: &str, _: &Cancel) -> Result<String, String> {
        let request: serde_json::Value = serde_json::from_str(arg).map_err(|e| e.to_string())?;
        let from = usize::try_from(request["from"].as_u64().ok_or("no page to read")?)
            .unwrap_or(usize::MAX);
        let mut files: Vec<(String, u64)> = std::fs::read_dir(&self.from)
            .map_err(|e| format!("{}: {e}", self.from.display()))?
            .flatten()
            .filter_map(|entry| {
                let meta = entry.metadata().ok()?;
                let name = entry.file_name().into_string().ok()?;
                meta.is_file().then_some((name, meta.len()))
            })
            .collect();
        files.sort();
        let page: Vec<_> = files
            .iter()
            .skip(from)
            .take(PAGE)
            .map(|(name, size)| serde_json::json!({ "name": name, "size": size }))
            .collect();
        let more = from.saturating_add(PAGE) < files.len();
        Ok(serde_json::json!({ "entries": page, "more": more }).to_string())
    }

    /// `{"files": [name, ...]}`: copies each file, with progress `{"done", "total"}` after each;
    /// the reply is `{"copied": n}`.
    fn files_copy(&self, arg: &str, job: &Job) -> Result<String, String> {
        let request: serde_json::Value = serde_json::from_str(arg).map_err(|e| e.to_string())?;
        let names: Vec<&str> = request["files"]
            .as_array()
            .ok_or("no files to copy")?
            .iter()
            .filter_map(|name| name.as_str())
            .collect();
        for (done, name) in names.iter().enumerate() {
            if job.cancelled() {
                return Err("stopped".to_string());
            }
            copy_file(&self.from, name, &self.to)?;
            job.progress(serde_json::json!({ "done": done + 1, "total": names.len() }).to_string());
        }
        Ok(serde_json::json!({ "copied": names.len() }).to_string())
    }
}

/// Copies the file `name` of `from` into `to`. A name is one plain file name: anything with a
/// path in it is refused. The copy goes to `<name>.part` first and is renamed at the end, so a
/// copy that is stopped or fails halfway never leaves half a file under the real name.
fn copy_file(from: &Path, name: &str, to: &Path) -> Result<(), String> {
    let plain = Path::new(name);
    if plain.components().count() != 1
        || !matches!(
            plain.components().next(),
            Some(std::path::Component::Normal(_))
        )
    {
        return Err(format!("{name} is not a file of the catalog"));
    }
    let target = to.join(name);
    let part = to.join(format!("{name}.part"));
    let copied =
        std::fs::copy(from.join(name), &part).and_then(|_| std::fs::rename(&part, &target));
    copied.map_err(|e| {
        let _ = std::fs::remove_file(&part);
        format!("{name}: {e}")
    })
}

#[cfg(test)]
mod tests {
    use super::{Files, copy_file};
    use punk_catalog::Commands;
    use punk_tui::Cancel;

    #[test]
    fn lists_by_page_and_copies_by_a_part_file() {
        let root = std::env::temp_dir().join(format!("punk-catalog-{}", std::process::id()));
        let (from, to) = (root.join("from"), root.join("to"));
        std::fs::create_dir_all(from.join("sub")).unwrap();
        std::fs::create_dir_all(&to).unwrap();
        std::fs::write(from.join("b.txt"), "bb").unwrap();
        std::fs::write(from.join("a.txt"), "a").unwrap();
        let files = Files {
            from: from.clone(),
            to: to.clone(),
        };

        // Folders are not in the catalog; files come by name.
        let page = files.catalog_page("{\"from\":0}", &Cancel::new()).unwrap();
        assert_eq!(
            page,
            "{\"entries\":[{\"name\":\"a.txt\",\"size\":1},{\"name\":\"b.txt\",\"size\":2}],\"more\":false}"
        );
        assert_eq!(
            files.catalog_page("{\"from\":2}", &Cancel::new()).unwrap(),
            "{\"entries\":[],\"more\":false}"
        );

        copy_file(&from, "a.txt", &to).unwrap();
        assert_eq!(std::fs::read_to_string(to.join("a.txt")).unwrap(), "a");
        assert!(!to.join("a.txt.part").exists());
        assert!(copy_file(&from, "gone.txt", &to).is_err());
        assert!(!to.join("gone.txt.part").exists());
        for name in ["../x", "sub/a", "/etc/passwd", ".."] {
            assert!(copy_file(&from, name, &to).is_err(), "{name}");
        }
        std::fs::remove_dir_all(&root).unwrap();
    }
}
