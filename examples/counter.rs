//! Independent SDK proof. Run with the CLI path followed by one or more counter bundles.
use appsim::{Client, LaunchOptions, Submission, Target, Tree, credential};
use std::error::Error;
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

type Result<T> = std::result::Result<T, Box<dyn Error>>;

fn element<'a>(tree: &'a Tree, id: &str) -> Result<&'a serde_json::Value> {
    tree.nodes
        .iter()
        .find(|node| node["id"] == id)
        .ok_or_else(|| format!("missing {id}").into())
}

fn center(tree: &Tree, id: &str) -> Result<(f64, f64)> {
    let frame = &element(tree, id)?["frame"];
    let point = |axis: usize| -> Result<f64> {
        Ok(frame[axis].as_f64().ok_or("invalid origin")?
            + frame[axis + 2].as_f64().ok_or("invalid size")? / 2.0)
    };
    Ok((point(0)?, point(1)?))
}

fn marker_matches(bytes: &[u8], x: usize, y: usize, first: bool) -> Result<bool> {
    let mut decoder = png::Decoder::new(Cursor::new(bytes)).read_info()?;
    let size = decoder
        .output_buffer_size()
        .filter(|size| *size <= 64 * 1024 * 1024)
        .ok_or("unsupported PNG size")?;
    let mut frame = vec![0; size];
    let info = decoder.next_frame(&mut frame)?;
    if x >= info.width as usize
        || y >= info.height as usize
        || info.bit_depth != png::BitDepth::Eight
        || !matches!(info.color_type, png::ColorType::Rgb | png::ColorType::Rgba)
    {
        return Err("unsupported counter image".into());
    }
    let start = y * info.line_size + x * info.color_type.samples();
    let [r, g, b] = frame[start..start + 3] else {
        unreachable!()
    };
    Ok(if first {
        r.saturating_sub(g.max(b)) > 40
    } else {
        g.saturating_sub(r.max(b)) > 40
    })
}

fn observe_marker(control: &mut appsim::Control, mut tree: Tree, initial: bool) -> Result<Tree> {
    let until = Instant::now() + Duration::from_secs(3);
    let expected = if initial { "0" } else { "1" };
    loop {
        if element(&tree, "count")?["label"] != expected {
            return Err("unexpected counter change".into());
        }
        let (x, y) = center(&tree, "marker")?;
        let image = control.capture()?;
        if image.geometry.revision == tree.geometry.revision
            && marker_matches(&image.png, x as usize, y as usize, initial)?
        {
            let verified = control.tree()?;
            if element(&verified, "count")?["label"] != expected {
                return Err("counter changed during capture".into());
            }
            if tree.geometry.revision == verified.geometry.revision {
                return Ok(verified);
            }
        }
        if Instant::now() >= until {
            return Err("marker did not converge".into());
        }
        std::thread::sleep(Duration::from_millis(50));
        tree = control.tree()?;
    }
}

fn wait_for_renewal(client: &Client, run: &Target, original: u64) -> Result<()> {
    let until = Instant::now() + Duration::from_secs(40);
    let mut renew = Instant::now() + Duration::from_secs(8);
    while Instant::now() < until {
        let status = client.status(run)?;
        if status.stage == "exited" {
            return Err("lease expired during renewal".into());
        }
        if status.health == "interactive"
            && status.expires_ms > original
            && status.last_probe_ms.is_some_and(|t| t > original)
        {
            println!("Observed a responsive UI past the original lease");
            return Ok(());
        }
        if Instant::now() >= renew {
            client.renew(run, &client.reserve()?)?;
            renew = Instant::now() + Duration::from_secs(8);
        }
        std::thread::sleep(Duration::from_millis(250));
    }
    Err("renewal not observed".into())
}

fn interact(client: &Client, run: &Target, build: &str) -> Result<()> {
    let original = client.status(run)?.expires_ms;
    let end = Instant::now() + Duration::from_secs(120);
    let mut renew = Instant::now() + Duration::from_secs(10);
    loop {
        let status = client.status(run)?;
        if status.health == "interactive" {
            break;
        }
        if status.stage == "exited" || Instant::now() >= end {
            return Err(format!("launch failed: {status:?}").into());
        }
        if Instant::now() >= renew {
            client.renew(run, &client.reserve()?)?;
            renew = Instant::now() + Duration::from_secs(10);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    client.renew(run, &client.reserve()?)?;
    if std::env::var("APPSIM_VERIFY_LEASE").as_deref() == Ok("1") {
        wait_for_renewal(client, run, original)?;
    }
    let mut control = client.connect(run)?;
    if control.hello["build"] != build {
        return Err("wrong build".into());
    }
    if control.hello["offline"] != true || !control.hello["loopback_port"].is_null() {
        return Err("unexpected network policy".into());
    }
    let commands = control.hello["commands"]
        .as_array()
        .ok_or("missing capabilities")?;
    for operation in ["tree", "touch", "shot"] {
        if !commands.iter().any(|name| name == operation) {
            return Err("missing capability".into());
        }
    }
    let end = Instant::now() + Duration::from_secs(8);
    let before = loop {
        let tree = control.tree()?;
        if ["count", "increment", "marker"]
            .iter()
            .all(|id| element(&tree, id).is_ok())
        {
            break tree;
        }
        if Instant::now() >= end {
            return Err("counter not ready".into());
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    let before = observe_marker(&mut control, before, true)?;
    let button = element(&before, "increment")?;
    if ["disabled", "covered", "offscreen"]
        .iter()
        .any(|k| button[*k] == true)
    {
        return Err("increment is unavailable".into());
    }
    let (x, y) = center(&before, "increment")?;
    let ticket = client.reserve()?;
    let receipt = control.tap(&ticket, &before.geometry, x, y)?;
    if !matches!(receipt,Submission::New(r) if r.dispatched) {
        return Err("tap outcome unknown".into());
    }
    let end = Instant::now() + Duration::from_secs(3);
    let after = loop {
        let tree = control.tree()?;
        if element(&tree, "count")?["label"] == "1" {
            break tree;
        }
        if Instant::now() >= end {
            // A negative result still needs an observable, unchanged counter.
            observe_marker(&mut control, tree, true)?;
            return Err("effect missing".into());
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    observe_marker(&mut control, after, false)?;
    Ok(())
}

fn close(client: &Client, run: &Target) -> Result<()> {
    client.stop(run)?;
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        let state = client.status(run)?;
        if state.stage == "exited" && state.cleanup == "complete" {
            if state.storage != "retained" || state.confirmed_ms.is_none() {
                return Err("missing retained state or exit confirmation".into());
            }
            // The terminal record can be visible before the supervisor
            // releases ownership. Only reconcile tests that lock. Wait
            // before reserving a ticket so disposal is submitted once.
            if !client.reconcile(run)?.held {
                break;
            }
        }
        if Instant::now() >= end {
            return Err("stop unconfirmed".into());
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let disposer = client.grant(run, "dispose")?;
    disposer.dispose(run, &disposer.reserve()?)?;
    for _ in 0..2 {
        let result = client.reconcile(run)?;
        if result.held
            || result.stage != "exited"
            || result.cleanup != "complete"
            || result.storage != "disposed"
        {
            return Err("cleanup failed".into());
        }
    }
    Ok(())
}

fn check(cli: &Path, app: &Path) -> Result<()> {
    let client = Client::new(cli, credential());
    let inspection = client.inspect(app)?;
    if inspection.architecture != "arm64" || inspection.platform != "ios-simulator" {
        return Err("unsupported build".into());
    }
    let ticket = client.reserve()?;
    let name = format!("counter-{}", &ticket[..12]);
    let options = LaunchOptions {
        offline: Some(true),
        ..LaunchOptions::default()
    };
    let run = client.launch_with_options(app, &inspection.build, &name, &ticket, options)?;
    let interaction = interact(&client, &run, &inspection.build);
    close(&client, &run)?;
    interaction?;
    if client.inspect(app)?.build != inspection.build {
        return Err("source changed".into());
    }
    println!(
        "{}: 0 to 1, green PNG marker, stopped and disposed",
        app.display()
    );
    Ok(())
}

fn main() -> Result<()> {
    let mut args = std::env::args_os().skip(1);
    let cli = PathBuf::from(args.next().ok_or("expected appsim executable")?);
    if args.len() == 0 {
        return Err("expected at least one fixture".into());
    }
    for arg in args {
        check(&cli, Path::new(&arg))?;
    }
    Ok(())
}
