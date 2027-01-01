// config — the settings Nix bakes in (a JSON file given with --config), and
// the command line the portal launcher (path-picker-script.nix) uses.

use std::collections::BTreeMap;
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use ratatui::style::Color;
use serde::Deserialize;

#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase", default)]
pub struct Config {
    /// Where a dialog opens, whatever the app suggested, until something is
    /// picked (then where the last pick was, unless that is gone).
    pub start_path: Option<String>,
    /// How many folder levels below the search root a search goes.
    pub max_depth: Option<usize>,
    /// The most matches one search keeps (best first).
    pub max_results: usize,
    /// Names (globs) left out of every search: .git, node_modules, …
    pub exclude_dirs: Vec<String>,
    /// Whole folders a search started above them leaves out.
    pub exclude_paths: Vec<String>,
    /// Aliases set in Nix; the ones made with alt+s are added to these.
    pub aliases: BTreeMap<String, String>,
    /// What alt+d runs, the paths appended. Empty: `gio trash`.
    pub trash_command: Vec<String>,
    /// Where copies, moves and deletes are logged for fct; None when fct
    /// is not imported.
    pub fct: Option<FctConfig>,
    /// Every machine the picker opens, including this one.
    pub machines: Vec<MachineConfig>,
    /// This machine's name among `machines`.
    pub this_machine: String,
    pub theme: ThemeHex,
    pub theme_file: Option<PathBuf>,
    /// The file this was read from: a job (jobs.rs) reads it too.
    #[serde(skip)]
    pub path: Option<PathBuf>,
}

/// fct's two places for records (matrix/home/fct).
#[derive(Deserialize, Clone, Debug, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct FctConfig {
    /// The journal's tag: matrix-fct.
    pub tag: String,
    /// fct's history file, one JSON record per line.
    pub log_path: String,
}

/// One machine, as Nix writes it (matrix/helpers/network-helper.nix).
#[derive(Deserialize, Clone, Debug, Default)]
#[serde(rename_all = "camelCase", default)]
pub struct MachineConfig {
    pub name: String,
    pub description: String,
    pub user: String,
    /// Its Tailscale address (a public server's own address).
    pub address: String,
    pub port: u16,
    /// The folder it opens in, on that machine: the user's home, the
    /// phone's shared storage.
    pub home: String,
    pub android: bool,
    /// The port a phone listens for adb on over the network (its host's
    /// android.adb.port); 0: not over the network.
    pub adb_port: u16,
    /// On the open internet, not one of the trusted machines (osiris).
    pub public: bool,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            start_path: None,
            max_depth: None,
            max_results: 1500,
            exclude_dirs: [".git", "node_modules", ".cache", ".direnv", "__pycache__", ".venv", "result"]
                .into_iter()
                .map(String::from)
                .collect(),
            exclude_paths: Vec::new(),
            aliases: BTreeMap::new(),
            trash_command: Vec::new(),
            fct: None,
            machines: Vec::new(),
            this_machine: String::new(),
            theme: ThemeHex::default(),
            theme_file: None,
            path: None,
        }
    }
}

impl Config {
    pub fn load(path: Option<&PathBuf>) -> Result<Self> {
        let Some(path) = path else {
            return Ok(Self::default());
        };
        let text = std::fs::read_to_string(path)
            .with_context(|| format!("reading {}", path.display()))?;
        let mut cfg: Self = serde_json::from_str(&text).with_context(|| format!("parsing {}", path.display()))?;
        // Read only the colors from the active profile. The paths, commands
        // and machine registry still come from the immutable config.
        if let Some(file) = &cfg.theme_file
            && let Ok(text) = std::fs::read_to_string(file)
            && let Ok(colors) = serde_json::from_str(&text)
        {
            cfg.theme = colors;
        }
        cfg.path = Some(path.clone());
        Ok(cfg)
    }
}

/// Its colors, as hex strings (xdg-portal.nix sets them).
#[derive(Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase", default)]
pub struct ThemeHex {
    pub bg: String,
    pub bg_alt: String,
    pub surface: String,
    pub surface_alt: String,
    pub fg: String,
    pub fg_dim: String,
    pub fg_muted: String,
    pub accent: String,
    pub accent_alt: String,
    pub success: String,
    pub warning: String,
    pub error: String,
    pub info: String,
    pub border: String,
    pub border_dim: String,
    pub selection_bg: String,
    pub selection_fg: String,
}

impl Default for ThemeHex {
    // The dark colors, so the picker looks right even without a config file.
    fn default() -> Self {
        let s = |x: &str| x.to_string();
        Self {
            bg: s("#232324"),
            bg_alt: s("#1a1a1a"),
            surface: s("#2a2a2a"),
            surface_alt: s("#33363e"),
            fg: s("#c6c6c6"),
            fg_dim: s("#8a8d95"),
            fg_muted: s("#4f5666"),
            accent: s("#4aa5f0"),
            accent_alt: s("#4dc4ff"),
            success: s("#8cc265"),
            warning: s("#d18f52"),
            error: s("#e05561"),
            info: s("#42b3c2"),
            border: s("#3a3d45"),
            border_dim: s("#2a2a2a"),
            selection_bg: s("#4a4d56"),
            selection_fg: s("#c6c6c6"),
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub struct Theme {
    pub bg: Color,
    pub surface: Color,
    pub fg: Color,
    pub fg_dim: Color,
    pub fg_muted: Color,
    pub accent: Color,
    pub accent_alt: Color,
    pub success: Color,
    pub warning: Color,
    pub error: Color,
    pub info: Color,
    pub border: Color,
    pub selection_bg: Color,
    pub selection_fg: Color,
    /// The accent as "#rrggbb", for tools that draw (the waveform).
    pub accent_hex: [u8; 3],
    pub fg_hex: [u8; 3],
}

pub fn hex(s: &str) -> Option<[u8; 3]> {
    let s = s.strip_prefix('#')?;
    if s.len() != 6 {
        return None;
    }
    let v = u32::from_str_radix(s, 16).ok()?;
    Some([(v >> 16) as u8, (v >> 8) as u8, v as u8])
}

impl Theme {
    pub fn from_hex(t: &ThemeHex) -> Self {
        let d = ThemeHex::default();
        let c = |s: &str, fallback: &str| {
            let [r, g, b] = hex(s).or_else(|| hex(fallback)).unwrap_or([200, 200, 200]);
            Color::Rgb(r, g, b)
        };
        Self {
            bg: c(&t.bg, &d.bg),
            surface: c(&t.surface, &d.surface),
            fg: c(&t.fg, &d.fg),
            fg_dim: c(&t.fg_dim, &d.fg_dim),
            fg_muted: c(&t.fg_muted, &d.fg_muted),
            accent: c(&t.accent, &d.accent),
            accent_alt: c(&t.accent_alt, &d.accent_alt),
            success: c(&t.success, &d.success),
            warning: c(&t.warning, &d.warning),
            error: c(&t.error, &d.error),
            info: c(&t.info, &d.info),
            border: c(&t.border, &d.border),
            selection_bg: c(&t.selection_bg, &d.selection_bg),
            selection_fg: c(&t.selection_fg, &d.selection_fg),
            accent_hex: hex(&t.accent).or_else(|| hex(&d.accent)).unwrap_or([74, 165, 240]),
            fg_hex: hex(&t.fg).or_else(|| hex(&d.fg)).unwrap_or([198, 198, 198]),
        }
    }
}

// ------------------------------------------------------------ command line

/// What the app asked for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Goal {
    Open { multiple: bool },
    Folder { multiple: bool },
    Save,
}

#[derive(Debug)]
pub struct Args {
    pub config: Option<PathBuf>,
    pub goal: Goal,
    /// The app's suggestion: a folder, or for a save the file it would write.
    pub suggested: Option<PathBuf>,
    /// Start here, whatever the last pick, startPath or the suggestion say
    /// (a run by hand starts in the folder the shell is in).
    pub start: Option<PathBuf>,
    /// Where the chosen paths go, one per line. None: stdout.
    pub out: Option<PathBuf>,
    /// Run this job (jobs.rs) instead of the dialog: how the picker starts
    /// a copy that goes on after it closes.
    pub job: Option<String>,
}

pub const USAGE: &str = "\
matrix-path-picker-tui — the keyboard file dialog

usage: matrix-path-picker-tui [--config FILE] [--mode MODE] [--suggested PATH] [--start DIR] [--out FILE]

It opens where the last pick was (a file in its folder, in focus).

  --mode       open (default), open-many, folder, folders, save
  --suggested  the folder to start in until something is picked; for save,
               the file the app would write
  --start      start in DIR, whatever the last pick, startPath and
               --suggested say
  --out        write the chosen paths here, one per line (default: stdout)

  --preview-text PATH   print what the preview pane shows for PATH, as text
  --job ID              run a copy, move or delete the picker started (it
                        starts these itself)

Exit status 0 when something was chosen, 1 when cancelled.";

impl Args {
    pub fn parse() -> Result<Self> {
        let mut args = Args {
            config: None,
            goal: Goal::Open { multiple: false },
            suggested: None,
            start: None,
            out: None,
            job: None,
        };
        let mut it = std::env::args().skip(1);
        while let Some(a) = it.next() {
            let mut value = |name: &str| {
                it.next()
                    .with_context(|| format!("{name} needs a value"))
            };
            match a.as_str() {
                "--config" => args.config = Some(PathBuf::from(value("--config")?)),
                "--suggested" => {
                    let v = value("--suggested")?;
                    if !v.is_empty() {
                        args.suggested = Some(PathBuf::from(v));
                    }
                }
                "--start" => {
                    let v = value("--start")?;
                    if !v.is_empty() {
                        args.start = Some(PathBuf::from(v));
                    }
                }
                "--out" => args.out = Some(PathBuf::from(value("--out")?)),
                "--job" => args.job = Some(value("--job")?),
                "--mode" => {
                    args.goal = match value("--mode")?.as_str() {
                        "open" => Goal::Open { multiple: false },
                        "open-many" => Goal::Open { multiple: true },
                        "folder" => Goal::Folder { multiple: false },
                        "folders" => Goal::Folder { multiple: true },
                        "save" => Goal::Save,
                        other => bail!("unknown mode {other:?}\n\n{USAGE}"),
                    }
                }
                "-h" | "--help" => {
                    println!("{USAGE}");
                    std::process::exit(0);
                }
                other => bail!("unknown argument {other:?}\n\n{USAGE}"),
            }
        }
        Ok(args)
    }
}
