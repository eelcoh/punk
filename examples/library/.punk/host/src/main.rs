//! The wiring: `punk-library <folder> [<kobo>]` shows the books of `<folder>/library.json`, on
//! ambit's native terminal. The app sees that folder and nothing else. Its host command
//! `books.copy` copies books from that folder to `<kobo>`, the folder the Kobo is mounted at.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use punk_library::{Commands, WithCommands};
use punk_tui::Job;

fn main() -> ExitCode {
    let Some(path) = std::env::args_os().nth(1) else {
        eprintln!("usage: punk-library <folder with library.json> [<folder of the Kobo>]");
        return ExitCode::from(2);
    };
    let copying = Copying {
        library: PathBuf::from(&path),
        kobo: std::env::args_os().nth(2).map(PathBuf::from),
    };
    let folder = match ambit_caps_dir_native::NativeDir::open(&path) {
        Ok(folder) => folder,
        Err(e) => {
            eprintln!("punk-library: can't open {}: {e}", path.to_string_lossy());
            return ExitCode::FAILURE;
        }
    };
    let app = punk_library::init(folder, ambit_caps_native::StdClock::new())
        .with_colors(colors())
        .with_commands(copying);
    match ambit_tui_native::run(app, Default::default()) {
        Ok(_) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("punk-library: {e}");
            ExitCode::FAILURE
        }
    }
}

/// The colours of this terminal: truecolor, 256 or 16 (from `COLORTERM` and `TERM`).
fn colors() -> punk_tui::Colors {
    let colorterm = std::env::var("COLORTERM").ok();
    let term = std::env::var("TERM").ok();
    punk_tui::Colors::detect(colorterm.as_deref(), term.as_deref())
}

/// The host commands of the library (`[tui.commands]` in punk.toml).
struct Copying {
    library: PathBuf,
    kobo: Option<PathBuf>,
}

impl Commands for Copying {
    /// `{"books": [id, ...]}`: copies each book (a path in the library folder) into the Kobo's
    /// folder, with progress `{"done": n, "total": n}` after each; the reply is `{"copied": n}`.
    fn books_copy(&self, arg: &str, job: &Job) -> Result<String, String> {
        let kobo = self
            .kobo
            .as_ref()
            .ok_or("no Kobo: start punk-library with the Kobo's folder as its second argument")?;
        let request: serde_json::Value = serde_json::from_str(arg).map_err(|e| e.to_string())?;
        let ids: Vec<&str> = request["books"]
            .as_array()
            .ok_or("no books to copy")?
            .iter()
            .filter_map(|id| id.as_str())
            .collect();
        for (done, id) in ids.iter().enumerate() {
            if job.cancelled() {
                return Err("stopped".to_string());
            }
            copy_book(&self.library, id, kobo)?;
            job.progress(serde_json::json!({ "done": done + 1, "total": ids.len() }).to_string());
        }
        Ok(serde_json::json!({ "copied": ids.len() }).to_string())
    }
}

/// Copies the book `id` (`books/dune.epub`) of the library into the Kobo's folder. An id that
/// would leave the library folder is refused.
fn copy_book(library: &Path, id: &str, kobo: &Path) -> Result<(), String> {
    let relative = Path::new(id);
    if relative.is_absolute()
        || relative
            .components()
            .any(|c| !matches!(c, std::path::Component::Normal(_)))
    {
        return Err(format!("{id} is not a book in the library"));
    }
    let name = relative
        .file_name()
        .ok_or(format!("{id} has no file name"))?;
    std::fs::copy(library.join(relative), kobo.join(name))
        .map(|_| ())
        .map_err(|e| format!("{id}: {e}"))
}
