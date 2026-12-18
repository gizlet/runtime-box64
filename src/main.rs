//! `launch`: Gizlet OS Schema 3 runner for the shared Box64 0.4.4 ARM64 runtime.
//!
//! Invoked by Gizlet OS Launcher as:
//!   `bin/launch run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- <args...>]`
//!
//! Launches `<root>/bin/box64 <entry> <args...>` against Gizlet OS Runtime 1
//! (preferring `bin/gizlet-run`, falling back to `lib/ld-linux-aarch64.so.1`),
//! optionally wrapping with `runtime-westonpack`'s `westonwrap.sh` when `--weston`
//! is passed, and optionally supervising a `gptokeyb2` companion when `--gptk` is set.

mod cli;

use cli::{
    EnvConfig, LaunchSpec, WritableDirs, env_config_from_process, parse_args, plan_engine_launch,
    plan_gptokeyb_launch, resolve_box64_bin, resolve_runtime_1, resolve_weston_root,
};
use std::ffi::{OsString, c_int};
use std::fs;
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, ExitCode, ExitStatus};
use std::sync::atomic::{AtomicI32, Ordering};
use std::thread;
use std::time::{Duration, Instant};

// Identical POSIX signal numbers on Linux (aarch64/x86_64) and macOS.
const SIGHUP: c_int = 1;
const SIGINT: c_int = 2;
const SIGKILL: c_int = 9;
const SIGTERM: c_int = 15;
const SIG_ERR: usize = usize::MAX;

static ENGINE_PID: AtomicI32 = AtomicI32::new(0);
static GPTOKEYB_PID: AtomicI32 = AtomicI32::new(0);
static RECEIVED_SIGNAL: AtomicI32 = AtomicI32::new(0);

unsafe extern "C" {
    fn signal(sig: c_int, handler: usize) -> usize;
    fn kill(pid: c_int, sig: c_int) -> c_int;
}

extern "C" fn forward_signal(sig: c_int) {
    let _ = RECEIVED_SIGNAL.compare_exchange(0, sig, Ordering::SeqCst, Ordering::SeqCst);
    let engine = ENGINE_PID.load(Ordering::Acquire);
    if engine > 0 {
        // SAFETY: kill(2) is async-signal-safe; engine > 0 targets only the tracked child PID.
        unsafe {
            kill(engine, sig);
        }
    }
    let gptk = GPTOKEYB_PID.load(Ordering::Acquire);
    if gptk > 0 {
        // SAFETY: kill(2) is async-signal-safe; gptk > 0 targets only the tracked child PID.
        unsafe {
            kill(gptk, sig);
        }
    }
}

struct SignalGuard {
    prev: [(c_int, usize); 3],
}

impl SignalGuard {
    fn install() -> Self {
        let handler = forward_signal as *const () as usize;
        let mut prev = [(SIGTERM, SIG_ERR), (SIGINT, SIG_ERR), (SIGHUP, SIG_ERR)];
        for (sig, slot) in &mut prev {
            // SAFETY: forward_signal has extern "C" fn(c_int) ABI and only runs async-signal-safe ops.
            *slot = unsafe { signal(*sig, handler) };
        }
        Self { prev }
    }
}

impl Drop for SignalGuard {
    fn drop(&mut self) {
        for &(sig, old) in &self.prev {
            if old != SIG_ERR {
                // SAFETY: restores the exact disposition returned earlier by signal(2).
                unsafe {
                    signal(sig, old);
                }
            }
        }
    }
}

fn send_signal(pid: c_int, sig: c_int) {
    if pid > 0 {
        // SAFETY: pid > 0 targets only an explicit child process.
        unsafe {
            kill(pid, sig);
        }
    }
}

fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
}

fn is_regular_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_file())
}

fn prepare_writable_dirs(save: &Path) -> Result<WritableDirs, String> {
    fs::create_dir_all(save)
        .map_err(|e| format!("failed to create save directory {}: {e}", save.display()))?;
    let save_root = fs::canonicalize(save)
        .map_err(|e| format!("failed to resolve save directory {}: {e}", save.display()))?;
    let dirs = WritableDirs {
        home: save_root.join("home"),
        tmp: save_root.join("tmp"),
        cache: save_root.join("cache"),
        mesa_cache: save_root.join("cache/mesa"),
        config: save_root.join("config"),
        data: save_root.join("data"),
        save_root,
    };
    for dir in [
        &dirs.home,
        &dirs.tmp,
        &dirs.cache,
        &dirs.mesa_cache,
        &dirs.config,
        &dirs.data,
    ] {
        fs::create_dir_all(dir)
            .map_err(|e| format!("failed to create writable directory {}: {e}", dir.display()))?;
    }
    Ok(dirs)
}

fn verify_file_under_root(flag: &str, canon_root: &Path, relpath: &str) -> Result<PathBuf, String> {
    let joined = canon_root.join(relpath);
    let canon_file = fs::canonicalize(&joined).map_err(|e| {
        format!(
            "{flag} {relpath:?} not found under {}: {e}",
            canon_root.display()
        )
    })?;
    if !canon_file.starts_with(canon_root) {
        return Err(format!(
            "{flag} {relpath:?} resolves outside {} ({})",
            canon_root.display(),
            canon_file.display()
        ));
    }
    // Intentionally allow non-executable regular files: TF2 is mounted `noexec`
    // and Box64 maps x86_64 ELFs in userspace without execve on the guest file.
    if !canon_file.is_file() {
        return Err(format!(
            "{flag} {relpath:?} ({}) is not a regular file",
            canon_file.display()
        ));
    }
    Ok(canon_file)
}

fn resolve_verified_entry(dir: &Path, entry: &str) -> Result<(PathBuf, PathBuf), String> {
    let canon_dir = fs::canonicalize(dir)
        .map_err(|e| format!("--dir {} is not accessible: {e}", dir.display()))?;
    if !canon_dir.is_dir() {
        return Err(format!("--dir {} is not a directory", dir.display()));
    }
    let canon_entry = verify_file_under_root("--entry", &canon_dir, entry)?;
    Ok((canon_dir, canon_entry))
}

fn resolve_verified_gptk(
    canon_dir: &Path,
    app_dir: Option<&Path>,
    gptk: &str,
) -> Result<PathBuf, String> {
    let primary = canon_dir.join(gptk);
    match fs::symlink_metadata(&primary) {
        Ok(_) => return verify_file_under_root("--gptk", canon_dir, gptk),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {}
        Err(err) => {
            return Err(format!(
                "--gptk {gptk:?} is not accessible under {}: {err}",
                canon_dir.display()
            ));
        }
    }

    if let Some(app_root) = app_dir.filter(|p| !p.as_os_str().is_empty())
        && let Ok(canon_app) = fs::canonicalize(app_root)
        && canon_app != canon_dir
        && canon_app.is_dir()
    {
        return verify_file_under_root("--gptk", &canon_app, gptk);
    }

    Err(format!(
        "--gptk {gptk:?} not found under {}",
        canon_dir.display()
    ))
}

fn resolve_anchored_box64(
    runner_root: Option<&Path>,
    self_exe: Option<&Path>,
) -> Result<(PathBuf, PathBuf), String> {
    let (runner_root_raw, _) = resolve_box64_bin(runner_root, self_exe, is_executable_file)?;
    let runner_root = fs::canonicalize(&runner_root_raw).unwrap_or(runner_root_raw);
    // Keep bin/box64 anchored under runner_root instead of canonicalizing it directly
    // so Box64 resolves <runner_root>/etc/box64.box64rc from its runtime prefix.
    let box64_bin = runner_root.join("bin/box64");
    Ok((runner_root, box64_bin))
}

fn prepare_launch(
    args: &[OsString],
    env: EnvConfig,
    self_exe: Option<&Path>,
) -> Result<(LaunchSpec, Option<LaunchSpec>), (u8, String)> {
    let cfg = parse_args(args, env).map_err(|err| (2, err))?;
    let (canon_dir, canon_entry) =
        resolve_verified_entry(&cfg.dir, &cfg.entry).map_err(|err| (2, err))?;
    let canon_gptk = match &cfg.gptk {
        Some(rel) => Some(
            resolve_verified_gptk(&canon_dir, cfg.env.app_dir.as_deref(), rel)
                .map_err(|err| (2, err))?,
        ),
        None => None,
    };
    let dirs = prepare_writable_dirs(&cfg.save).map_err(|err| (1, err))?;
    let (runner_root, box64_bin) =
        resolve_anchored_box64(cfg.env.runner_root.as_deref(), self_exe)
            .map_err(|err| (127, err))?;

    let runtime_1_raw = resolve_runtime_1(cfg.env.runtime_1.as_deref(), is_executable_file);
    let runtime_1 = fs::canonicalize(&runtime_1_raw).unwrap_or(runtime_1_raw);

    let weston_root = if cfg.weston {
        let (root, warning) = resolve_weston_root(cfg.env.runtimes_json.as_deref());
        if let Some(msg) = warning {
            eprintln!("launch: warning: {msg}");
        }
        Some(root)
    } else {
        None
    };

    let engine_spec = plan_engine_launch(
        &cfg,
        &canon_dir,
        &canon_entry,
        &dirs,
        &runtime_1,
        &runner_root,
        &box64_bin,
        weston_root.as_deref(),
        is_executable_file,
        is_regular_file,
        |p| p.is_dir(),
    )
    .map_err(|err| (127, err))?;

    let gptk_spec = match canon_gptk {
        Some(gptk_path) => Some(
            plan_gptokeyb_launch(
                &cfg,
                &canon_dir,
                &gptk_path,
                &dirs,
                &runtime_1,
                is_executable_file,
                is_regular_file,
                |p| p.is_dir(),
            )
            .map_err(|err| (127, err))?,
        ),
        None => None,
    };

    Ok((engine_spec, gptk_spec))
}

fn command_from_spec(spec: &LaunchSpec) -> Command {
    let mut cmd = Command::new(&spec.program);
    cmd.args(&spec.args).current_dir(&spec.current_dir);
    for (k, v) in &spec.env {
        cmd.env(k, v);
    }
    cmd
}

fn io_err_exit_code(err: &io::Error) -> u8 {
    match err.kind() {
        io::ErrorKind::PermissionDenied => 126,
        _ => 127,
    }
}

fn signal_exit_code(sig: c_int) -> u8 {
    ((128 + sig) & 0xff) as u8
}

fn status_exit_code(status: ExitStatus) -> u8 {
    if let Some(code) = status.code() {
        (code & 0xff) as u8
    } else if let Some(sig) = status.signal() {
        signal_exit_code(sig as c_int)
    } else {
        1
    }
}

fn exec_spec(spec: &LaunchSpec) -> ExitCode {
    let err = command_from_spec(spec).exec();
    eprintln!("launch: failed to exec {}: {err}", spec.program.display());
    ExitCode::from(io_err_exit_code(&err))
}

fn terminate_child(child: &mut Child, pid_slot: &AtomicI32) {
    // Disarm async signal forwarding before polling/reaping so a recycled PID
    // can never be signaled once try_wait/wait collects this child.
    pid_slot.store(0, Ordering::Release);

    if matches!(child.try_wait(), Ok(Some(_))) {
        return;
    }

    let pid = child.id() as c_int;
    send_signal(pid, SIGTERM);

    let deadline = Instant::now() + Duration::from_secs(1);
    loop {
        match child.try_wait() {
            Ok(Some(_)) => return,
            Ok(None) => {}
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
        if Instant::now() >= deadline {
            break;
        }
        thread::sleep(Duration::from_millis(25));
    }

    send_signal(pid, SIGKILL);
    loop {
        match child.wait() {
            Ok(_) => break,
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
}

fn run_supervised(gptk_spec: &LaunchSpec, engine_spec: &LaunchSpec) -> u8 {
    ENGINE_PID.store(0, Ordering::SeqCst);
    GPTOKEYB_PID.store(0, Ordering::SeqCst);
    RECEIVED_SIGNAL.store(0, Ordering::SeqCst);

    let _guard = SignalGuard::install();

    // Spawn gptokeyb2 before engine/westonwrap.sh intentionally: gptokeyb2 only
    // initializes SDL_INIT_GAMECONTROLLER | SDL_INIT_TIMER (never Wayland/X11)
    // and injects events via the inherited launcher-provided GIZLET_UINPUT_SOCK
    // AF_UNIX broker into kernel uinput (read by Weston's libinput), so it does
    // not need WAYLAND_DISPLAY or DISPLAY.
    let mut gptk_child = match command_from_spec(gptk_spec).spawn() {
        Ok(child) => child,
        Err(err) => {
            eprintln!(
                "launch: failed to spawn gptokeyb2 ({}): {err}",
                gptk_spec.program.display()
            );
            return io_err_exit_code(&err);
        }
    };
    let gptk_pid = gptk_child.id() as c_int;
    GPTOKEYB_PID.store(gptk_pid, Ordering::Release);

    let early_sig = RECEIVED_SIGNAL.load(Ordering::Acquire);
    if early_sig != 0 {
        terminate_child(&mut gptk_child, &GPTOKEYB_PID);
        return signal_exit_code(early_sig);
    }

    let mut engine_child = match command_from_spec(engine_spec).spawn() {
        Ok(child) => child,
        Err(err) => {
            eprintln!(
                "launch: failed to spawn {}: {err}",
                engine_spec.program.display()
            );
            terminate_child(&mut gptk_child, &GPTOKEYB_PID);
            return io_err_exit_code(&err);
        }
    };
    let engine_pid = engine_child.id() as c_int;
    ENGINE_PID.store(engine_pid, Ordering::Release);

    let sig = RECEIVED_SIGNAL.load(Ordering::Acquire);
    if sig != 0 {
        send_signal(engine_pid, sig);
        send_signal(gptk_pid, sig);
    }

    let wait_res = loop {
        match engine_child.wait() {
            Ok(status) => break Ok(status),
            Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
            Err(err) => break Err(err),
        }
    };
    ENGINE_PID.store(0, Ordering::Release);
    terminate_child(&mut gptk_child, &GPTOKEYB_PID);

    match wait_res {
        Ok(status) => status_exit_code(status),
        Err(err) => {
            eprintln!("launch: failed waiting for engine process: {err}");
            1
        }
    }
}

fn main() -> ExitCode {
    let args: Vec<OsString> = std::env::args_os().skip(1).collect();
    let env = env_config_from_process();
    let self_exe = std::env::current_exe().ok();

    match prepare_launch(&args, env, self_exe.as_deref()) {
        Ok((engine_spec, Some(gptk_spec))) => {
            ExitCode::from(run_supervised(&gptk_spec, &engine_spec))
        }
        Ok((engine_spec, None)) => exec_spec(&engine_spec),
        Err((code, err)) => {
            eprintln!("launch: {err}");
            ExitCode::from(code)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::sync::Mutex;
    use std::sync::atomic::AtomicU64;
    use std::time::{SystemTime, UNIX_EPOCH};

    static SUPERVISE_LOCK: Mutex<()> = Mutex::new(());
    static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

    fn make_temp_dir(label: &str) -> PathBuf {
        let base = std::env::var_os("TEST_TMPDIR")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let path = base.join(format!(
            "box64-launch-test-{label}-{}-{nanos}-{seq}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn write_exec_script(path: &Path, body: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, body).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn pid_alive(pid: c_int) -> bool {
        if pid <= 0 {
            return false;
        }
        // SAFETY: kill(pid, 0) checks process existence without sending a signal.
        unsafe { kill(pid, 0) == 0 }
    }

    #[test]
    fn resolve_verified_entry_accepts_non_executable_and_blocks_escape_and_dir() {
        let root = make_temp_dir("entry");
        let app = root.join("app");
        fs::create_dir_all(app.join("subdir")).unwrap();
        let outside = root.join("outside.x86_64");
        fs::write(&outside, b"\x7fELF").unwrap();

        let game = app.join("game.x86_64");
        fs::write(&game, b"\x7fELF").unwrap();
        fs::set_permissions(&game, fs::Permissions::from_mode(0o444)).unwrap();

        symlink(&game, app.join("inner-link.x86_64")).unwrap();
        symlink(&outside, app.join("escape.x86_64")).unwrap();

        let (canon_dir, canon_entry) = resolve_verified_entry(&app, "game.x86_64").unwrap();
        assert_eq!(canon_entry, canon_dir.join("game.x86_64"));

        let (_, canon_link) = resolve_verified_entry(&app, "inner-link.x86_64").unwrap();
        assert_eq!(canon_link, canon_dir.join("game.x86_64"));

        let err = resolve_verified_entry(&app, "escape.x86_64").unwrap_err();
        assert!(err.contains("outside"), "unexpected error: {err}");

        let dir_err = resolve_verified_entry(&app, "subdir").unwrap_err();
        assert!(
            dir_err.contains("regular file"),
            "unexpected error: {dir_err}"
        );

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn resolve_verified_gptk_falls_back_to_app_dir_and_blocks_escape() {
        let root = make_temp_dir("gptk");
        let payload = root.join("payload");
        let app = root.join("app");
        fs::create_dir_all(&payload).unwrap();
        fs::create_dir_all(&app).unwrap();
        let outside = root.join("outside.gptk");
        fs::write(&outside, "a = space\n").unwrap();
        fs::write(app.join("controls.gptk"), "a = space\n").unwrap();
        symlink(&outside, payload.join("escape.gptk")).unwrap();
        symlink(&outside, app.join("app-escape.gptk")).unwrap();

        let canon_payload = fs::canonicalize(&payload).unwrap();
        let canon_app = fs::canonicalize(&app).unwrap();

        let found = resolve_verified_gptk(&canon_payload, Some(&app), "controls.gptk").unwrap();
        assert_eq!(found, canon_app.join("controls.gptk"));

        fs::write(payload.join("controls.gptk"), "b = esc\n").unwrap();
        let primary = resolve_verified_gptk(&canon_payload, Some(&app), "controls.gptk").unwrap();
        assert_eq!(primary, canon_payload.join("controls.gptk"));

        let err = resolve_verified_gptk(&canon_payload, Some(&app), "escape.gptk").unwrap_err();
        assert!(err.contains("outside"), "unexpected error: {err}");

        let err2 =
            resolve_verified_gptk(&canon_payload, Some(&app), "app-escape.gptk").unwrap_err();
        assert!(err2.contains("outside"), "unexpected error: {err2}");

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn resolve_anchored_box64_keeps_path_under_runner_root() {
        let root = make_temp_dir("anchor");
        let runner = root.join("runner");
        let external = root.join("external");
        fs::create_dir_all(runner.join("bin")).unwrap();
        fs::create_dir_all(&external).unwrap();
        let real_bin = external.join("box64-real");
        write_exec_script(&real_bin, "#!/bin/sh\nexit 0\n");
        symlink(&real_bin, runner.join("bin/box64")).unwrap();

        let (resolved_root, resolved_bin) =
            resolve_anchored_box64(Some(&runner), None).unwrap();
        let canon_runner = fs::canonicalize(&runner).unwrap();
        assert_eq!(resolved_root, canon_runner);
        assert_eq!(resolved_bin, canon_runner.join("bin/box64"));

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn prepare_writable_dirs_creates_expected_layout() {
        let root = make_temp_dir("save");
        let save = root.join("nested/save");
        let dirs = prepare_writable_dirs(&save).unwrap();
        assert!(dirs.save_root.is_absolute());
        assert!(dirs.home.is_dir());
        assert!(dirs.tmp.is_dir());
        assert!(dirs.cache.is_dir());
        assert!(dirs.mesa_cache.is_dir());
        assert!(dirs.config.is_dir());
        assert!(dirs.data.is_dir());
        assert_eq!(dirs.mesa_cache, dirs.cache.join("mesa"));
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn subprocess_default_and_weston_modes_and_missing_westonpack() {
        let root = make_temp_dir("e2e");
        let app = root.join("app");
        let save = root.join("save");
        let runner = root.join("runner");
        let rt1 = root.join("rt1");
        let weston = root.join("weston");
        let log_file = root.join("run.log");
        fs::create_dir_all(&app).unwrap();
        fs::create_dir_all(&weston).unwrap();

        // Non-executable x86_64 guest file (simulating noexec TF2 mount).
        let game = app.join("game.x86_64");
        fs::write(&game, b"\x7fELF").unwrap();
        fs::set_permissions(&game, fs::Permissions::from_mode(0o644)).unwrap();

        write_exec_script(&runner.join("bin/box64"), "#!/bin/sh\nexit 0\n");
        let fake_loader = rt1.join("bin/gizlet-run");
        write_exec_script(
            &fake_loader,
            &format!(
                "#!/bin/sh\n\
                 {{\n\
                   printf 'MODE=loader\\n'\n\
                   printf 'PWD=%s\\n' \"$PWD\"\n\
                   printf 'HOME=%s\\n' \"$HOME\"\n\
                   printf 'TMPDIR=%s\\n' \"$TMPDIR\"\n\
                   printf 'XDG_CACHE_HOME=%s\\n' \"$XDG_CACHE_HOME\"\n\
                   printf 'XDG_CONFIG_HOME=%s\\n' \"$XDG_CONFIG_HOME\"\n\
                   printf 'XDG_DATA_HOME=%s\\n' \"$XDG_DATA_HOME\"\n\
                   printf 'MESA_SHADER_CACHE_DIR=%s\\n' \"$MESA_SHADER_CACHE_DIR\"\n\
                   printf 'GIZLET_SAVE_DIR=%s\\n' \"$GIZLET_SAVE_DIR\"\n\
                   printf 'GIZLET_RUNTIME_1=%s\\n' \"$GIZLET_RUNTIME_1\"\n\
                   printf 'LD_PRELOAD=%s\\n' \"${{LD_PRELOAD:-UNSET}}\"\n\
                   printf 'WESTON_DISABLE_XWAYLAND=%s\\n' \"${{WESTON_DISABLE_XWAYLAND:-UNSET}}\"\n\
                   for a in \"$@\"; do printf 'ARG=%s\\n' \"$a\"; done\n\
                 }} > \"{log}\"\n",
                log = log_file.display()
            ),
        );

        let base_env = EnvConfig {
            runner_root: Some(runner.clone()),
            runtime_1: Some(rt1.clone()),
            ..EnvConfig::default()
        };

        // 1. Default mode runs fake gizlet-run directly.
        let args: Vec<OsString> = [
            "run",
            &format!("--dir={}", app.display()),
            "--entry=game.x86_64",
            &format!("--save={}", save.display()),
            "--",
            "--foo",
            "bar",
        ]
        .iter()
        .map(OsString::from)
        .collect();
        let (spec, gptk) = prepare_launch(&args, base_env.clone(), None).unwrap();
        assert!(gptk.is_none());
        let mut cmd = Command::new("/bin/sh");
        cmd.arg(&spec.program)
            .args(&spec.args)
            .current_dir(&spec.current_dir)
            .env_remove("LD_PRELOAD")
            .env_remove("WESTON_DISABLE_XWAYLAND");
        for (k, v) in &spec.env {
            cmd.env(k, v);
        }
        assert!(cmd.status().unwrap().success());

        let canon_app = fs::canonicalize(&app).unwrap();
        let canon_save = fs::canonicalize(&save).unwrap();
        let canon_runner = fs::canonicalize(&runner).unwrap();
        let canon_rt1 = fs::canonicalize(&rt1).unwrap();
        let out = fs::read_to_string(&log_file).unwrap();
        assert!(out.contains("MODE=loader\n"), "{out}");
        assert!(out.contains(&format!("PWD={}\n", canon_app.display())), "{out}");
        assert!(out.contains(&format!("HOME={}/home\n", canon_save.display())), "{out}");
        assert!(out.contains(&format!("MESA_SHADER_CACHE_DIR={}/cache/mesa\n", canon_save.display())), "{out}");
        assert!(out.contains(&format!("GIZLET_RUNTIME_1={}\n", canon_rt1.display())), "{out}");
        assert!(out.contains("LD_PRELOAD=UNSET\n"), "{out}");
        assert!(out.contains("WESTON_DISABLE_XWAYLAND=UNSET\n"), "{out}");
        assert!(out.contains(&format!("ARG={}/bin/box64\n", canon_runner.display())), "{out}");
        assert!(out.contains(&format!("ARG={}/game.x86_64\n", canon_app.display())), "{out}");
        assert!(out.contains("ARG=--foo\nARG=bar\n"), "{out}");

        // 2. --weston without westonwrap.sh fails with exit code 127 and manifest hint.
        let runtimes_json = format!(
            r#"[{{"id":"io.gizlet.runtime-westonpack","mount_names":["westonpack.squashfs"],"path":"{}"}}]"#,
            weston.display()
        );
        let weston_env = EnvConfig {
            runtimes_json: Some(runtimes_json),
            ..base_env
        };
        let weston_args: Vec<OsString> = [
            "run",
            &format!("--dir={}", app.display()),
            "--entry=game.x86_64",
            &format!("--save={}", save.display()),
            "--",
            "--weston",
            "--x11-arg",
        ]
        .iter()
        .map(OsString::from)
        .collect();
        let (code, err) = prepare_launch(&weston_args, weston_env.clone(), None).unwrap_err();
        assert_eq!(code, 127);
        assert!(
            err.contains(r#"runtimes = ["github.com/gizlet/runtime-westonpack"]"#),
            "{err}"
        );

        // 3. --weston with westonwrap.sh invokes /bin/sh westonwrap.sh drm gl kiosk system ...
        write_exec_script(
            &weston.join("westonwrap.sh"),
            &format!(
                "#!/bin/sh\n\
                 {{\n\
                   printf 'MODE=weston\\n'\n\
                   printf 'WESTON_DISABLE_XWAYLAND=%s\\n' \"${{WESTON_DISABLE_XWAYLAND:-UNSET}}\"\n\
                   for a in \"$@\"; do printf 'ARG=%s\\n' \"$a\"; done\n\
                 }} > \"{log}\"\n",
                log = log_file.display()
            ),
        );
        let (w_spec, _) = prepare_launch(&weston_args, weston_env, None).unwrap();
        let mut w_cmd = command_from_spec(&w_spec);
        w_cmd.env_remove("WESTON_DISABLE_XWAYLAND");
        assert!(w_cmd.status().unwrap().success());
        let w_out = fs::read_to_string(&log_file).unwrap();
        assert!(w_out.contains("MODE=weston\n"), "{w_out}");
        assert!(w_out.contains("WESTON_DISABLE_XWAYLAND=UNSET\n"), "{w_out}");
        assert!(
            w_out.contains(&format!(
                "ARG=drm\nARG=gl\nARG=kiosk\nARG=system\nARG={}/bin/gizlet-run\nARG={}/bin/box64\nARG={}/game.x86_64\nARG=--x11-arg\n",
                canon_rt1.display(),
                canon_runner.display(),
                canon_app.display(),
            )),
            "{w_out}"
        );

        // 4. Traversal returns exit code 2.
        let bad_args: Vec<OsString> = [
            "run",
            &format!("--dir={}", app.display()),
            "--entry=../escape",
            &format!("--save={}", save.display()),
        ]
        .iter()
        .map(OsString::from)
        .collect();
        let (bad_code, _) = prepare_launch(&bad_args, EnvConfig::default(), None).unwrap_err();
        assert_eq!(bad_code, 2);

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn run_supervised_terminates_fake_gptokeyb_on_engine_exit() {
        let _lock = SUPERVISE_LOCK.lock().unwrap();
        let root = make_temp_dir("supervise");
        let pid_file = root.join("gptk.pid");
        let term_file = root.join("gptk.term");
        let gptk_script = root.join("fake-gptokeyb2.sh");
        let engine_script = root.join("fake-engine.sh");

        write_exec_script(
            &gptk_script,
            &format!(
                "#!/bin/sh\n\
                 sleep 30 &\n\
                 spid=$!\n\
                 trap 'kill \"$spid\" 2>/dev/null || true; echo terminated > \"{term}\"; exit 0' TERM\n\
                 echo $$ > \"{pid}\"\n\
                 wait \"$spid\" 2>/dev/null || true\n",
                term = term_file.display(),
                pid = pid_file.display(),
            ),
        );
        write_exec_script(
            &engine_script,
            &format!(
                "#!/bin/sh\n\
                 i=0\n\
                 while [ ! -s \"{pid}\" ] && [ \"$i\" -lt 100 ]; do sleep 0.02; i=$((i+1)); done\n\
                 exit 42\n",
                pid = pid_file.display(),
            ),
        );

        let gptk_spec = LaunchSpec {
            program: PathBuf::from("/bin/sh"),
            args: vec![gptk_script.into_os_string()],
            env: Vec::new(),
            current_dir: root.clone(),
        };
        let engine_spec = LaunchSpec {
            program: PathBuf::from("/bin/sh"),
            args: vec![engine_script.into_os_string()],
            env: Vec::new(),
            current_dir: root.clone(),
        };

        let code = run_supervised(&gptk_spec, &engine_spec);
        assert_eq!(code, 42);

        let pid_text = fs::read_to_string(&pid_file).unwrap();
        let gptk_pid: c_int = pid_text.trim().parse().unwrap();
        assert!(
            !pid_alive(gptk_pid),
            "fake gptokeyb2 PID {gptk_pid} still alive"
        );
        assert!(
            term_file.is_file(),
            "fake gptokeyb2 did not receive SIGTERM"
        );

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn run_supervised_kills_gptokeyb_when_engine_fails_and_maps_signal_exit() {
        let _lock = SUPERVISE_LOCK.lock().unwrap();
        let root = make_temp_dir("supervise-err");
        let pid_file = root.join("gptk.pid");
        let gptk_script = root.join("fake-gptokeyb2.sh");

        write_exec_script(
            &gptk_script,
            &format!(
                "#!/bin/sh\n\
                 sleep 30 &\n\
                 spid=$!\n\
                 trap 'kill \"$spid\" 2>/dev/null || true; exit 0' TERM\n\
                 echo $$ > \"{pid}\"\n\
                 wait \"$spid\" 2>/dev/null || true\n",
                pid = pid_file.display(),
            ),
        );

        let gptk_spec = LaunchSpec {
            program: PathBuf::from("/bin/sh"),
            args: vec![gptk_script.into_os_string()],
            env: Vec::new(),
            current_dir: root.clone(),
        };
        let missing_engine = LaunchSpec {
            program: root.join("does-not-exist"),
            args: Vec::new(),
            env: Vec::new(),
            current_dir: root.clone(),
        };
        let code = run_supervised(&gptk_spec, &missing_engine);
        assert_eq!(code, 127);
        if let Ok(pid_text) = fs::read_to_string(&pid_file)
            && let Ok(pid) = pid_text.trim().parse::<c_int>()
        {
            assert!(
                !pid_alive(pid),
                "gptokeyb2 leaked after engine spawn failure"
            );
        }

        // Engine killed by SIGTERM -> 128 + 15 = 143.
        let sig_engine = LaunchSpec {
            program: PathBuf::from("/bin/sh"),
            args: vec![OsString::from("-c"), OsString::from("kill -TERM $$")],
            env: Vec::new(),
            current_dir: root.clone(),
        };
        let sig_code = run_supervised(&gptk_spec, &sig_engine);
        assert_eq!(sig_code, 143);

        fs::remove_dir_all(&root).unwrap();
    }
}
