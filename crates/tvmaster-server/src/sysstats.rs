//! What this machine is and how hard it is working: the processor, memory, load, disks, what TVMaster
//! and its FFmpeg encoders use, and a rough guess at how many more channels it could carry.

use crate::AppState;
use axum::{extract::State, Json};
use serde_json::{json, Value};
use std::sync::{Mutex, OnceLock};
use sysinfo::{Disks, Pid, ProcessesToUpdate, System};
use tvmaster_render::info::ListItem;

fn system() -> &'static Mutex<System> {
    static S: OnceLock<Mutex<System>> = OnceLock::new();
    S.get_or_init(|| Mutex::new(System::new()))
}

fn in_container() -> bool {
    std::path::Path::new("/.dockerenv").exists()
        || std::fs::read_to_string("/proc/1/cgroup").is_ok_and(|t| {
            t.contains("docker") || t.contains("kubepods") || t.contains("containerd")
        })
}

/// The disk a path lives on: the one whose mount point is the longest prefix of it.
fn disk_for<'a>(disks: &'a Disks, path: &std::path::Path) -> Option<&'a sysinfo::Disk> {
    disks
        .list()
        .iter()
        .filter(|d| path.starts_with(d.mount_point()))
        .max_by_key(|d| d.mount_point().as_os_str().len())
}

/// A rough guess at how many more channels fit, from what the encoders cost now (or what one usually
/// costs when none are running) and the processor and memory that are free.
fn capacity(
    cores: f64,
    used_cores: f64,
    encoders: usize,
    ffmpeg_cores: f64,
    hardware: bool,
    avail_mem: u64,
) -> Value {
    let default_cost = if hardware { 0.35 } else { 1.6 };
    let per_channel = if encoders > 0 && ffmpeg_cores > 0.2 {
        (ffmpeg_cores / encoders as f64).clamp(0.2, 4.0)
    } else {
        default_cost
    };
    // keep a fifth of the machine free for everything else
    let free_cores = (cores * 0.8 - used_cores).max(0.0);
    let by_cpu = (free_cores / per_channel).floor() as i64;
    // about 150 MB for each encoder and what it reads
    let by_mem = (avail_mem as f64 / (150.0 * 1024.0 * 1024.0)).floor() as i64;
    let more = by_cpu.min(by_mem).max(0);
    json!({
        "per_channel_cores": (per_channel * 100.0).round() / 100.0,
        "measured": encoders > 0 && ffmpeg_cores > 0.2,
        "free_cores": (free_cores * 100.0).round() / 100.0,
        "more_channels": more,
        "limited_by": if by_mem < by_cpu { "memory" } else { "processor" },
    })
}

/// What can only be asked of this server (the rest comes from the machine).
pub(crate) struct Facts {
    pub data_dir: Option<std::path::PathBuf>,
    pub lib_paths: Vec<(i64, String)>,
    pub hardware: bool,
}

/// Read the machine now. Blocks (it looks at every process and disk).
pub(crate) fn collect(f: Facts) -> Value {
    let Facts {
        data_dir,
        lib_paths,
        hardware,
    } = f;
    let mut sys = system().lock().unwrap_or_else(|p| p.into_inner());
    sys.refresh_cpu_usage();
    sys.refresh_memory();
    sys.refresh_processes(ProcessesToUpdate::All, true);
    let me = sysinfo::get_current_pid().ok();
    let cores = sys.cpus().len().max(1);
    let cpu_pct = sys.global_cpu_usage();
    let load = System::load_average();
    let cg = sys.cgroup_limits();
    let (mem_total, mem_avail) = match &cg {
        Some(c) if c.total_memory > 0 && c.total_memory < sys.total_memory() => {
            (c.total_memory, c.free_memory)
        }
        _ => {
            let avail = sys.available_memory();
            // some systems (macOS) do not say what is available: it is what is not used
            let avail = if avail == 0 {
                sys.total_memory().saturating_sub(sys.used_memory())
            } else {
                avail
            };
            (sys.total_memory(), avail)
        }
    };
    // TVMaster itself, and every FFmpeg (its encoders and probes)
    let mine = me.and_then(|p| sys.process(p)).map(|p| {
            json!({
                "pid": p.pid().as_u32(), "cpu_pct": p.cpu_usage(), "memory": p.memory(), "uptime_s": p.run_time(),
            })
        });
    let mut ff: Vec<(Pid, f32, u64)> = sys
        .processes()
        .iter()
        .filter(|(_, p)| {
            // threads are listed as processes on Linux: count each encoder once
            p.thread_kind().is_none()
                && p.name()
                    .to_string_lossy()
                    .to_lowercase()
                    .starts_with("ffmpeg")
        })
        .map(|(pid, p)| (*pid, p.cpu_usage(), p.memory()))
        .collect();
    ff.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
    let ff_cores: f64 = ff.iter().map(|f| f.1.max(0.0) as f64 / 100.0).sum();
    let ff_mem: u64 = ff.iter().map(|f| f.2).sum();
    // What is being used: the busier of the processor right now and the recent load (a machine
    // that has been queueing work for minutes is not as free as this instant's reading says).
    let used_cores =
        ((cpu_pct as f64 / 100.0) * cores as f64).max(load.one.min(cores as f64 * 1.5));

    let disks = Disks::new_with_refreshed_list();
    let mut shown: Vec<Value> = Vec::new();
    let mut add = |what: String, path: &std::path::Path| {
        if let Some(d) = disk_for(&disks, path) {
            let mount = d.mount_point().to_string_lossy().to_string();
            if let Some(existing) = shown.iter_mut().find(|x| x["mount"] == mount.as_str()) {
                let uses = existing["used_for"].as_array_mut().unwrap();
                uses.push(json!(what));
            } else {
                shown.push(json!({
                        "mount": mount, "name": d.name().to_string_lossy(), "fs": d.file_system().to_string_lossy(),
                        "total": d.total_space(), "free": d.available_space(), "used_for": [what],
                    }));
            }
        }
    };
    if let Some(d) = &data_dir {
        add("TVMaster's data".into(), d);
    }
    for (_, p) in &lib_paths {
        add(
            format!(
                "media: {}",
                p.rsplit(['/', '\\']).find(|x| !x.is_empty()).unwrap_or(p)
            ),
            std::path::Path::new(p),
        );
    }

    json!({
        "host": {
            "name": System::host_name(), "os": System::name(), "os_version": System::os_version(),
            "kernel": System::kernel_version(), "arch": std::env::consts::ARCH,
            "cpu_model": sys.cpus().first().map(|c| c.brand().trim().to_string()),
            "threads": cores, "cores": sys.physical_core_count(),
            "uptime_s": System::uptime(), "container": in_container(),
        },
        "cpu": {
            "usage_pct": cpu_pct,
            "per_core": sys.cpus().iter().map(|c| c.cpu_usage()).collect::<Vec<_>>(),
            "load": [load.one, load.five, load.fifteen],
        },
        "memory": {
            "total": mem_total, "available": mem_avail, "used": mem_total.saturating_sub(mem_avail),
            "swap_total": sys.total_swap(), "swap_used": sys.used_swap(),
            "limited_by_container": cg.is_some_and(|c| c.total_memory > 0 && c.total_memory < sys.total_memory()),
        },
        "tvmaster": mine,
        "ffmpeg": {
            "processes": ff.len(), "cpu_cores": ff_cores, "memory": ff_mem,
            "top": ff.iter().take(6).map(|f| json!({ "pid": f.0.as_u32(), "cpu_pct": f.1, "memory": f.2 })).collect::<Vec<_>>(),
        },
        "disks": shown,
        "capacity": capacity(cores as f64, used_cores, ff.len(), ff_cores, hardware, mem_avail),
    })
}

fn gb(n: u64) -> String {
    let g = n as f64 / (1u64 << 30) as f64;
    if g >= 1024.0 {
        format!("{:.1} TB", g / 1024.0)
    } else if g >= 10.0 {
        format!("{g:.0} GB")
    } else {
        format!("{g:.1} GB")
    }
}

fn span(s: u64) -> String {
    let (d, h, m) = (s / 86_400, (s % 86_400) / 3600, (s % 3600) / 60);
    if d > 0 {
        format!("{d}d {h}h")
    } else if h > 0 {
        format!("{h}h {m}m")
    } else {
        format!("{m}m")
    }
}

/// The lines of an info channel's "server status" page, from a reading of the machine.
pub(crate) fn rows(v: &Value, on_air: &[String], files: i64) -> Vec<ListItem> {
    let n = |p: &str| v.pointer(p).and_then(Value::as_u64).unwrap_or(0);
    let f = |p: &str| v.pointer(p).and_then(Value::as_f64).unwrap_or(0.0);
    let s = |p: &str| v.pointer(p).and_then(Value::as_str).unwrap_or("");
    let row = |tag: &str, text: String, sub: String| ListItem {
        tag: tag.to_string(),
        text,
        sub,
    };
    let threads = n("/host/threads");
    let load = |i: usize| f(&format!("/cpu/load/{i}"));
    let mut out = vec![
        row(
            "CPU",
            format!("Processor {:.0}% busy", f("/cpu/usage_pct")),
            format!(
                "{} · {threads} threads · load {:.1}, {:.1}, {:.1}",
                s("/host/cpu_model"),
                load(0),
                load(1),
                load(2)
            ),
        ),
        row(
            "RAM",
            format!(
                "Memory {} of {} in use",
                gb(n("/memory/used")),
                gb(n("/memory/total"))
            ),
            format!("{} free", gb(n("/memory/available"))),
        ),
    ];
    // One line a drive: in a container the same drive shows up once for each folder mounted from it.
    let mut drives: Vec<((u64, u64), Vec<&str>)> = Vec::new();
    for d in v["disks"].as_array().map(Vec::as_slice).unwrap_or(&[]) {
        let size = (
            d["free"].as_u64().unwrap_or(0),
            d["total"].as_u64().unwrap_or(0),
        );
        let used_for = d["used_for"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str);
        match drives.iter_mut().find(|(k, _)| *k == size) {
            Some((_, list)) => list.extend(used_for),
            None => drives.push((size, used_for.collect())),
        }
    }
    for ((free, total), used_for) in drives {
        out.push(row(
            "HDD",
            format!("{} free of {}", gb(free), gb(total)),
            used_for.join(", "),
        ));
    }
    out.push(row(
        "TV",
        match on_air.len() {
            0 => "No channels encoding".to_string(),
            1 => "1 channel on air".to_string(),
            k => format!("{k} channels on air"),
        },
        if on_air.is_empty() {
            "They start when someone tunes in".to_string()
        } else {
            on_air.join(", ")
        },
    ));
    out.push(row(
        "LIB",
        format!("{files} files in the library"),
        format!(
            "{} more channels would fit, roughly",
            n("/capacity/more_channels")
        ),
    ));
    out.push(row(
        "UP",
        format!("Running for {}", span(n("/tvmaster/uptime_s"))),
        format!(
            "TVMaster {} on {} · machine up {}",
            env!("CARGO_PKG_VERSION"),
            [s("/host/os"), s("/host/os_version")].join(" ").trim(),
            span(n("/host/uptime_s"))
        ),
    ));
    out
}

/// The server status page's lines, read now. `db` is locked only long enough to count the library,
/// and names channels as people know them.
pub(crate) fn server_rows(
    db: &std::sync::Arc<Mutex<rusqlite::Connection>>,
    data_dir: Option<std::path::PathBuf>,
    hardware: bool,
    on_air: &[String],
) -> Vec<ListItem> {
    let (lib_paths, names, files) = {
        let db = db.lock().unwrap_or_else(|p| p.into_inner());
        let libs = tvmaster_db::list_libraries(&db).unwrap_or_default();
        let ids: Vec<i64> = libs.iter().map(|l| l.id).collect();
        let files = tvmaster_db::list_media_in_libraries(&db, &ids)
            .map(|m| m.len() as i64)
            .unwrap_or(0);
        let channels = tvmaster_db::list_channels(&db).unwrap_or_default();
        let names: Vec<String> = on_air
            .iter()
            .map(|id| {
                channels
                    .iter()
                    .find(|c| &c.id == id)
                    .map_or_else(|| id.clone(), |c| c.name.clone())
            })
            .collect();
        (
            libs.into_iter().map(|l| (l.id, l.path)).collect(),
            names,
            files,
        )
    };
    let v = collect(Facts {
        data_dir,
        lib_paths,
        hardware,
    });
    rows(&v, &names, files)
}

/// `GET /api/v1/system/stats`: the machine and what it is doing right now. Poll it every few seconds.
pub async fn stats(State(s): State<AppState>) -> Json<Value> {
    let on_air: Vec<String> = s
        .playout
        .as_ref()
        .map(|p| p.running())
        .unwrap_or_default()
        .into_iter()
        // the guide window's commercials are an internal stream, not a channel
        .filter(|c| c != tvmaster_core::COMMERCIAL_CHANNEL)
        .collect();
    let encoder = s.playout.as_ref().map(|p| p.config().encoder.name());
    let facts = Facts {
        data_dir: s.data_dir.clone(),
        lib_paths: tvmaster_db::list_libraries(&s.db())
            .unwrap_or_default()
            .into_iter()
            .map(|l| (l.id, l.path))
            .collect(),
        hardware: encoder.is_some_and(|e| e != "software"),
    };
    let mut v = tokio::task::spawn_blocking(move || collect(facts))
        .await
        .unwrap_or(Value::Null);
    v["encoder"] = json!(encoder);
    v["on_air"] = json!(on_air);
    v["version"] = json!(env!("CARGO_PKG_VERSION"));
    Json(v)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_status_page_says_it_in_words_and_copes_with_missing_numbers() {
        let v = json!({
            "host": { "threads": 4, "cpu_model": "i3", "uptime_s": 90_000 },
            "cpu": { "usage_pct": 41.4, "load": [1.0, 0.5, 0.25] },
            "memory": { "used": 1u64 << 30, "total": 4u64 << 30, "available": 3u64 << 30 },
            "disks": [
                { "free": 500u64 << 30, "total": 915u64 << 30, "used_for": ["TVMaster's data"] },
                { "free": 500u64 << 30, "total": 915u64 << 30, "used_for": ["media: TV Shows"] },
            ],
        });
        let r = rows(&v, &["Treehouse".to_string()], 12);
        assert!(r.iter().any(|x| x.text == "Processor 41% busy"));
        assert!(r.iter().any(|x| x.text == "Memory 1.0 GB of 4.0 GB in use"));
        assert_eq!(r.iter().filter(|x| x.tag == "HDD").count(), 1);
        assert!(r.iter().any(|x| x.text == "500 GB free of 915 GB"));
        assert!(r.iter().any(|x| x.sub == "Treehouse"));
        // an empty reading still draws something sensible
        assert!(rows(&Value::Null, &[], 0).len() >= 4);
    }
}
